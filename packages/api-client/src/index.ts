// Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

import type {
  OperationBody,
  OperationId,
  OperationMap,
  OperationPathParams,
  OperationQuery,
  OperationResponse,
} from "./generated/openapi.js";
import { operationAliases, operations } from "./generated/openapi.js";

export * from "./generated/openapi.js";

type EmptyRecord = Record<string, never>;
type HeaderValues = Record<string, string>;
type LegacyId = keyof typeof operationAliases;
type ClientOperationId = OperationId | LegacyId;
type CanonicalId<K extends ClientOperationId> = K extends LegacyId
  ? (typeof operationAliases)[K]
  : K & OperationId;

function isLegacyId(id: ClientOperationId): id is LegacyId {
  return Object.hasOwn(operationAliases, id);
}

// Include mixed-case names inferred at the call site without expanding every
// possible capitalization into thousands of union members.
type KeyHeader<H extends HeaderValues> =
  | "Idempotency-Key"
  | "idempotency-key"
  | "IDEMPOTENCY-KEY"
  | {
      [Name in keyof H & string]: Lowercase<Name> extends "idempotency-key"
        ? Name
        : never;
    }[keyof H & string];

type RequiredHeader<Name extends string> = Name extends string
  ? Record<Name, string>
  : never;

type IdempotencyOptions<
  K extends OperationId,
  H extends HeaderValues,
> = OperationMap[K] extends {
  headers: { "Idempotency-Key": string };
}
  ? { idempotencyKey: string } | { headers: RequiredHeader<KeyHeader<H>> }
  : OperationMap[K] extends { headers: { "Idempotency-Key"?: string } }
    ? { idempotencyKey?: string | undefined }
    : {
        idempotencyKey?: never;
        headers?: Partial<Record<KeyHeader<H>, never>> | undefined;
      };

type OperationOptions<K extends OperationId, H extends HeaderValues> = ([
  OperationPathParams<K>,
] extends [EmptyRecord]
  ? { path?: never }
  : { path: OperationPathParams<K> }) &
  ([OperationQuery<K>] extends [EmptyRecord]
    ? { query?: never }
    : Record<never, never> extends OperationQuery<K>
      ? { query?: OperationQuery<K> | undefined }
      : { query: OperationQuery<K> }) &
  ([OperationBody<K>] extends [never]
    ? { body?: never }
    : undefined extends OperationBody<K>
      ? { body?: OperationBody<K> }
      : { body: OperationBody<K> }) &
  IdempotencyOptions<K, H> & {
    headers?: H | undefined;
    signal?: AbortSignal | undefined;
  };

export type ApiOperationOptions<
  K extends ClientOperationId,
  H extends HeaderValues = HeaderValues,
> = K extends ClientOperationId ? OperationOptions<CanonicalId<K>, H> : never;

// Keep each operation paired with its own options even when K is a union.
type OperationArguments<
  K extends ClientOperationId,
  H extends HeaderValues,
> = K extends ClientOperationId
  ? Record<never, never> extends ApiOperationOptions<K, H>
    ? [operationId: K, options?: ApiOperationOptions<K, H>]
    : [operationId: K, options: ApiOperationOptions<K, H>]
  : never;

export interface BackfillApiClientOptions {
  token: string;
  baseUrl: string;
  fetch?: typeof fetch | undefined;
  headers?: HeaderValues | undefined;
}

export interface RawRequestOptions {
  binary?: boolean | undefined;
  body?: unknown;
  headers?: HeaderValues | undefined;
  idempotencyKey?: string | undefined;
  query?: Record<string, unknown> | undefined;
  signal?: AbortSignal | undefined;
}

export class BackfillApiError extends Error {
  readonly body: unknown;
  declare readonly code?: string;
  declare readonly requestId?: string;
  readonly response: Response;
  readonly status: number;

  constructor(response: Response, body: unknown) {
    const message = response.ok
      ? `Invalid JSON response (HTTP ${response.status})`
      : errorField(body, "message") ||
        response.statusText ||
        `HTTP ${response.status}`;

    super(message);
    this.name = "BackfillApiError";
    this.body = body;
    const code = errorField(body, "code");
    const requestId =
      errorField(body, "request_id") || response.headers.get("x-request-id");
    if (code !== undefined) this.code = code;
    if (requestId) this.requestId = requestId;
    this.response = response;
    this.status = response.status;
  }
}

export class BackfillApiClient {
  private readonly baseUrl: string;
  private readonly defaultHeaders: Record<string, string>;
  private readonly fetchImpl: typeof fetch | undefined;
  private readonly token: string;

  constructor(options: BackfillApiClientOptions) {
    this.baseUrl = normalizeBaseUrl(options.baseUrl);
    if (typeof options.token !== "string" || !options.token.trim()) {
      throw new TypeError("token must not be blank");
    }
    this.defaultHeaders = { ...options.headers };
    this.fetchImpl = options.fetch;
    this.token = options.token.trim();
  }

  operation<H extends HeaderValues>(
    operationId: "queryDatasetData",
    options: ApiOperationOptions<"queryDatasetData", H> & {
      query: { format: "csv" };
    },
  ): Promise<string>;
  operation<H extends HeaderValues>(
    operationId: "queryDatasetData",
    options: ApiOperationOptions<"queryDatasetData", H> & {
      query?: { format?: "json" } | undefined;
    },
  ): Promise<Exclude<OperationResponse<"queryDatasetData">, string>>;
  operation<K extends ClientOperationId, H extends HeaderValues = HeaderValues>(
    ...args: OperationArguments<K, H>
  ): Promise<OperationResponse<CanonicalId<K>>>;
  async operation(
    operationId: ClientOperationId,
    options: RawRequestOptions & { path?: unknown } = {},
  ): Promise<unknown> {
    const id = isLegacyId(operationId)
      ? operationAliases[operationId]
      : operationId;
    if (!Object.hasOwn(operations, id)) {
      throw new TypeError(`Unknown operation: ${operationId}`);
    }
    const operation = operations[id];
    const path = interpolatePath(operation.path, options.path);
    return this.send(
      operation.method,
      path,
      { ...options, binary: "binary" in operation && operation.binary },
      "idempotency" in operation ? operation.idempotency : "unsupported",
    );
  }

  request<T>(
    method: string,
    path: string,
    options: RawRequestOptions = {},
  ): Promise<T> {
    return this.send(method, path, options, "optional");
  }

  private async send<T>(
    method: string,
    path: string,
    options: RawRequestOptions,
    idempotency: "required" | "optional" | "unsupported",
  ): Promise<T> {
    // Concatenating an unprefixed path can change the host receiving the token.
    if (!path.startsWith("/")) {
      throw new TypeError("Request paths must begin with /");
    }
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

    const headers = new Headers({
      // The API router negotiates JSON even for CSV pages and download errors.
      Accept: options.binary
        ? "*/*"
        : options.query?.format === "csv"
          ? "text/csv, application/json"
          : "application/json",
    });
    applyHeaders(headers, this.defaultHeaders);
    if (options.headers) applyHeaders(headers, options.headers);
    headers.set("Authorization", `Bearer ${this.token}`);

    if (options.idempotencyKey !== undefined) {
      applyHeaders(headers, { "Idempotency-Key": options.idempotencyKey });
    }
    if (idempotency === "required" && !headers.has("Idempotency-Key")) {
      throw new TypeError("Idempotency-Key is required for this operation");
    }
    if (idempotency === "unsupported" && headers.has("Idempotency-Key")) {
      throw new TypeError(
        "Idempotency-Key is not supported for this operation",
      );
    }

    const init: RequestInit = { headers, method };
    if (options.signal !== undefined) init.signal = options.signal;

    if (options.body !== undefined) {
      if (!headers.has("Content-Type"))
        headers.set("Content-Type", "application/json");
      init.body =
        typeof options.body === "string"
          ? options.body
          : JSON.stringify(options.body);
    }

    // Read the global lazily and never pass the client as the fetch receiver.
    const { fetchImpl } = this;
    const response = await (fetchImpl
      ? fetchImpl(url, init)
      : globalThis.fetch(url, init));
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

function normalizeBaseUrl(baseUrl: string): string {
  const value = typeof baseUrl === "string" ? baseUrl.trim() : "";
  const message =
    "baseUrl must be an absolute HTTP(S) URL without credentials, a query or a fragment";
  // URL accepts shorthand like https:host and hides empty ? and # delimiters.
  if (!/^https?:\/\/[^/]/i.test(value) || /[?#\\\s]/.test(value)) {
    throw new TypeError(message);
  }
  let url: URL;
  try {
    url = new URL(value);
  } catch {
    throw new TypeError(message);
  }
  if (url.username || url.password) throw new TypeError(message);
  return url.href.replace(/\/+$/, "");
}

function applyHeaders(headers: Headers, values: HeaderValues): void {
  for (const [name, value] of Object.entries(values)) {
    if (name.toLowerCase() === "idempotency-key") {
      const key = value.trim();
      if (!key) throw new TypeError("idempotencyKey must not be blank");
      if (key.length > 255 || /[^\x21-\x7e]/.test(key))
        throw new TypeError(
          "Idempotency-Key must be 1–255 visible ASCII characters",
        );
      const previous = headers.get(name);
      if (previous !== null && previous !== key) {
        throw new TypeError("Conflicting Idempotency-Key values");
      }
      headers.set(name, key);
      continue;
    }
    headers.set(name, value);
  }
}

async function parseResponseBody(response: Response): Promise<unknown> {
  if (response.status === 204 || response.status === 205) return undefined;

  const contentType = response.headers
    .get("content-type")
    ?.split(";")[0]
    ?.trim()
    .toLowerCase();

  if (contentType === "application/json" || contentType?.endsWith("+json")) {
    const text = await response.text();
    try {
      return JSON.parse(text);
    } catch {
      throw new BackfillApiError(response, text);
    }
  }

  return response.text();
}

function interpolatePath(path: string, params: unknown): string {
  return path.replace(/\{([^{}]+)\}/g, (placeholder, key: string) => {
    const value =
      params && typeof params === "object" && Object.hasOwn(params, key)
        ? (params as Record<string, unknown>)[key]
        : undefined;
    if (
      typeof value !== "string" ||
      ["", ".", "..", placeholder].includes(value.trim())
    ) {
      throw new TypeError(`Invalid or missing path parameter: ${key}`);
    }
    return encodeURIComponent(value);
  });
}

function errorField(body: unknown, field: string): string | undefined {
  if (!body || typeof body !== "object") return undefined;
  const value = (body as Record<string, unknown>)[field];
  return typeof value === "string" ? value : undefined;
}
