// Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

import type {
  OperationBody,
  OperationId,
  OperationMap,
  OperationPathParams,
  OperationQuery,
  OperationResponse,
} from "./generated/openapi.js";
import { operations } from "./generated/openapi.js";

export * from "./generated/openapi.js";

type EmptyRecord = Record<string, never>;

type IdempotencyOptions<K extends OperationId> = OperationMap[K] extends {
  headers: { "Idempotency-Key": string };
}
  ?
      | { idempotencyKey: string }
      | {
          headers:
            | { "Idempotency-Key": string }
            | { "idempotency-key": string };
        }
  : { idempotencyKey?: string };

export type ApiOperationOptions<K extends OperationId> = ([
  OperationPathParams<K>,
] extends [EmptyRecord]
  ? { path?: never }
  : { path: OperationPathParams<K> }) &
  ([OperationQuery<K>] extends [EmptyRecord]
    ? { query?: never }
    : Record<never, never> extends OperationQuery<K>
      ? { query?: OperationQuery<K> }
      : { query: OperationQuery<K> }) &
  ([OperationBody<K>] extends [never]
    ? { body?: never }
    : undefined extends OperationBody<K>
      ? { body?: OperationBody<K> }
      : { body: OperationBody<K> }) &
  IdempotencyOptions<K> & {
    headers?: Record<string, string>;
    signal?: AbortSignal;
  };

export interface BackfillApiClientOptions {
  token: string;
  baseUrl: string;
  fetch?: typeof fetch;
  headers?: Record<string, string>;
}

export interface RawRequestOptions {
  binary?: boolean;
  body?: unknown;
  headers?: Record<string, string>;
  idempotencyKey?: string;
  query?: Record<string, unknown>;
  signal?: AbortSignal;
}

export class BackfillApiError extends Error {
  readonly body: unknown;
  readonly code?: string;
  readonly requestId?: string;
  readonly response: Response;
  readonly status: number;

  constructor(response: Response, body: unknown) {
    const message =
      errorField(body, "message") ??
      response.statusText ??
      `HTTP ${response.status}`;

    super(message);
    this.name = "BackfillApiError";
    this.body = body;
    this.code = errorField(body, "code");
    this.requestId = errorField(body, "request_id");
    this.response = response;
    this.status = response.status;
  }
}

export class BackfillApiClient {
  private readonly baseUrl: string;
  private readonly defaultHeaders: Record<string, string>;
  private readonly fetchImpl: typeof fetch;
  private readonly token: string;

  constructor(options: BackfillApiClientOptions) {
    if (!options.baseUrl?.trim()) {
      throw new Error("baseUrl must be the URL of your Backfill instance");
    }
    this.baseUrl = options.baseUrl.replace(/\/+$/, "");
    this.defaultHeaders = options.headers ?? {};
    this.fetchImpl = options.fetch ?? fetch;
    this.token = options.token;
  }

  operation(
    operationId: "queryDatasetData",
    options: ApiOperationOptions<"queryDatasetData"> & {
      query: { format: "csv" };
    },
  ): Promise<string>;
  operation(
    operationId: "queryDatasetData",
    options: ApiOperationOptions<"queryDatasetData"> & {
      query?: { format?: "json" };
    },
  ): Promise<Exclude<OperationResponse<"queryDatasetData">, string>>;
  operation<K extends OperationId>(
    operationId: K,
    options: ApiOperationOptions<K>,
  ): Promise<OperationResponse<K>>;
  async operation(
    operationId: OperationId,
    options: RawRequestOptions & { path?: unknown },
  ): Promise<unknown> {
    const operation = operations[operationId];
    const path = interpolatePath(operation.path, options.path);
    return this.request(operation.method, path, {
      ...options,
      binary: "binary" in operation && operation.binary,
    });
  }

  async request<T>(
    method: string,
    path: string,
    options: RawRequestOptions = {},
  ): Promise<T> {
    const url = new URL(`${this.baseUrl}${path}`);

    for (const [key, value] of Object.entries(options.query ?? {})) {
      if (value === undefined || value === null) continue;
      if (typeof value === "object" && !Array.isArray(value)) {
        // OpenAPI deepObject query parameters, e.g. dimensions[location].
        for (const [name, field] of Object.entries(value)) {
          if (field != null)
            url.searchParams.set(`${key}[${name}]`, String(field));
        }
      } else {
        url.searchParams.set(key, String(value));
      }
    }

    const headers: Record<string, string> = {
      // The API router negotiates JSON even for CSV pages and download errors.
      Accept: options.binary
        ? "*/*"
        : options.query?.format === "csv"
          ? "text/csv, application/json"
          : "application/json",
      ...this.defaultHeaders,
      ...options.headers,
      Authorization: `Bearer ${this.token}`,
    };

    const init: RequestInit = {
      headers,
      method,
      signal: options.signal,
    };

    if (options.body !== undefined) {
      headers["Content-Type"] = headers["Content-Type"] ?? "application/json";
      init.body =
        typeof options.body === "string"
          ? options.body
          : JSON.stringify(options.body);
    }

    if (options.idempotencyKey !== undefined) {
      if (!options.idempotencyKey.trim()) {
        throw new TypeError("idempotencyKey must not be blank");
      }
      headers["Idempotency-Key"] = options.idempotencyKey;
    }

    // Browsers reject native fetch when called with the client as its receiver.
    const { fetchImpl } = this;
    const response = await fetchImpl(url, init);
    const body =
      response.ok && options.binary
        ? await response.arrayBuffer()
        : await parseResponseBody(response);

    if (!response.ok) {
      throw new BackfillApiError(response, body);
    }

    return body as T;
  }
}

async function parseResponseBody(response: Response): Promise<unknown> {
  if (response.status === 204) return undefined;

  const contentType = response.headers
    .get("content-type")
    ?.split(";")[0]
    .trim()
    .toLowerCase();

  if (contentType === "application/json" || contentType?.endsWith("+json")) {
    return response.json();
  }

  return response.text();
}

function interpolatePath(path: string, params: unknown): string {
  if (!params || typeof params !== "object") return path;

  return Object.entries(params as Record<string, unknown>).reduce(
    (interpolated, [key, value]) =>
      interpolated.replace(`{${key}}`, encodeURIComponent(String(value))),
    path,
  );
}

function errorField(body: unknown, field: string): string | undefined {
  if (!body || typeof body !== "object") return undefined;
  const value = (body as Record<string, unknown>)[field];
  return typeof value === "string" ? value : undefined;
}
