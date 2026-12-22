// Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

import type {
  OperationBody,
  OperationId,
  OperationMap,
  OperationPathParams,
  OperationQuery,
  OperationResponse,
} from "./generated/openapi.js";
import {
  GeneratedResources,
  operationAliases,
  operations,
  resourceOperations,
} from "./generated/openapi.js";

export * from "./generated/openapi.js";

type EmptyRecord = Record<string, never>;
type Descriptor<K extends OperationId> = (typeof operations)[K];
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

type RequestOptions<
  K extends OperationId,
  H extends HeaderValues,
> = IdempotencyOptions<K, H> & {
  headers?: H | undefined;
  signal?: AbortSignal | undefined;
};

type OperationOptions<K extends OperationId, H extends HeaderValues> = ([
  OperationPathParams<K>,
] extends [EmptyRecord]
  ? { path?: never }
  : { path: OperationPathParams<K> }) &
  (Descriptor<K> extends { query: "required" }
    ? { query: OperationQuery<K> }
    : Descriptor<K> extends { query: "optional" }
      ? { query?: OperationQuery<K> | undefined }
      : { query?: never }) &
  (Descriptor<K> extends { body: "required" }
    ? { body: OperationBody<K> }
    : Descriptor<K> extends { body: "optional" }
      ? { body?: OperationBody<K> }
      : { body?: never }) &
  RequestOptions<K, H>;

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

// A required body is positional. Optional bodies (journal confirmation)
// travel with the options so callers can supply a key without a placeholder.
export type ResourceOptions<
  K extends OperationId,
  H extends HeaderValues = HeaderValues,
> = RequestOptions<K, H> & {
  path?: never;
  query?: never;
  binary?: never;
  body?: Descriptor<K> extends { body: "optional" } ? OperationBody<K> : never;
};

type ResourceArguments<K extends OperationId, H extends HeaderValues> = [
  ...([OperationPathParams<K>] extends [EmptyRecord]
    ? []
    : OperationPathParams<K> extends { item_id: string }
      ? [id: string, itemId: string]
      : [id: string]),
  ...(Descriptor<K> extends { query: "required" }
    ? [query: OperationQuery<K>]
    : Descriptor<K> extends { query: "optional" }
      ? [query?: OperationQuery<K> | undefined]
      : []),
  ...(Descriptor<K> extends { body: "required" }
    ? [body: OperationBody<K>]
    : []),
  ...(Record<never, never> extends IdempotencyOptions<K, H>
    ? [options?: ResourceOptions<K, H> | undefined]
    : [options: ResourceOptions<K, H>]),
];

type DatasetQuery = OperationQuery<"queryDatasetData">;
export interface QueryDataset {
  <H extends HeaderValues>(
    id: string,
    query: DatasetQuery & { format: "csv" },
    options?: ResourceOptions<"queryDatasetData", H>,
  ): Promise<string>;
  <H extends HeaderValues>(
    id: string,
    query?: DatasetQuery & { format?: "json" },
    options?: ResourceOptions<"queryDatasetData", H>,
  ): Promise<Exclude<OperationResponse<"queryDatasetData">, string>>;
  <H extends HeaderValues>(
    id: string,
    query?: DatasetQuery,
    options?: ResourceOptions<"queryDatasetData", H>,
  ): Promise<OperationResponse<"queryDatasetData">>;
}

type ResourceMethod<K extends OperationId> = K extends "queryDatasetData"
  ? QueryDataset
  : <H extends HeaderValues = HeaderValues>(
      ...args: ResourceArguments<K, H>
    ) => Promise<OperationResponse<K>>;

type ResourceMap = typeof resourceOperations;
export type ApiResources = {
  [R in keyof ResourceMap]: {
    [M in keyof ResourceMap[R]]: ResourceMethod<
      ResourceMap[R][M] & OperationId
    >;
  };
};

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

export class BackfillApiClient extends GeneratedResources<ApiResources> {
  readonly #transport: BackfillApiClientOptions;

  constructor(options: BackfillApiClientOptions) {
    super();
    const baseUrl = normalizeBaseUrl(options.baseUrl);
    if (typeof options.token !== "string" || !options.token.trim()) {
      throw new TypeError("token must not be blank");
    }
    this.#transport = {
      baseUrl,
      headers: { ...options.headers },
      fetch: options.fetch,
      token: options.token.trim(),
    };
  }

  /** Native login is available without configuring a separate API key. */
  static createOperatorSession(
    options: Pick<BackfillApiClientOptions, "baseUrl" | "fetch">,
    body: OperationBody<"createOperatorSession">,
    signal?: AbortSignal,
  ): Promise<OperationResponse<"createOperatorSession">> {
    const { method, path } = operations.createOperatorSession;
    return BackfillApiClient.send(
      { baseUrl: normalizeBaseUrl(options.baseUrl), fetch: options.fetch },
      method,
      path,
      { body, signal },
      "unsupported",
      "native",
    );
  }

  // Replace the inherited getter on first use. Detached methods keep their client.
  protected bindResource<R extends keyof ResourceMap>(
    name: R,
  ): ApiResources[R] {
    const methods = Object.fromEntries(
      Object.entries(resourceOperations[name]).map(([method, id]) => [
        method,
        (...args: unknown[]) => this.resourceRequest(id, args),
      ]),
    ) as ApiResources[R];
    if (Object.isExtensible(this))
      Object.defineProperty(this, name, { value: methods });
    return methods;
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
    return this.dispatch(id, options);
  }

  private async resourceRequest(
    id: OperationId,
    args: unknown[],
  ): Promise<unknown> {
    const operation = operations[id];
    let index = 0;
    const path = operation.path.includes("{item_id}")
      ? { id: args[index++], item_id: args[index++] }
      : operation.path.includes("{id}")
        ? { id: args[index++] }
        : undefined;
    const query =
      "query" in operation
        ? (args[index++] as RawRequestOptions["query"])
        : undefined;
    if ("query" in operation && operation.query === "required" && query == null)
      throw new TypeError(`${id} requires a query`);
    // A misplaced options object could put sensitive headers in the URL.
    if (
      query != null &&
      ["headers", "signal", "idempotencyKey"].some((key) =>
        Object.hasOwn(query, key),
      )
    )
      throw new TypeError(`${id} takes request options after the query`);

    const bodyMode = "body" in operation ? operation.body : undefined;
    const body = bodyMode === "required" ? args[index++] : undefined;
    if (bodyMode === "required" && body == null)
      throw new TypeError(`${id} requires a request body`);

    const options = (args[index] ?? {}) as RawRequestOptions;
    return this.dispatch(id, {
      path,
      query,
      body: bodyMode === "optional" ? options.body : body,
      headers: options.headers,
      signal: options.signal,
      idempotencyKey: options.idempotencyKey,
    });
  }

  private dispatch(
    id: OperationId,
    options: RawRequestOptions & { path?: unknown },
  ): Promise<unknown> {
    const operation = operations[id];
    const path = interpolatePath(operation.path, options.path);
    return BackfillApiClient.send(
      this.#transport,
      operation.method,
      path,
      { ...options, binary: "binary" in operation && operation.binary },
      "idempotency" in operation ? operation.idempotency : "unsupported",
      "authentication" in operation ? operation.authentication : "api",
    );
  }

  request<T>(
    method: string,
    path: string,
    options: RawRequestOptions = {},
  ): Promise<T> {
    return BackfillApiClient.send(
      this.#transport,
      method,
      path,
      options,
      "optional",
      "api",
    );
  }

  private static async send<T>(
    transport: Omit<BackfillApiClientOptions, "token"> & { token?: string },
    method: string,
    path: string,
    options: RawRequestOptions,
    idempotency: "required" | "optional" | "unsupported",
    authentication: "api" | "operator" | "native",
  ): Promise<T> {
    // Concatenating an unprefixed path can change the host receiving the token.
    if (!path.startsWith("/")) {
      throw new TypeError("Request paths must begin with /");
    }
    const url = new URL(`${transport.baseUrl}${path}`);
    if (
      authentication !== "api" &&
      url.protocol !== "https:" &&
      !["localhost", "127.0.0.1", "[::1]"].includes(url.hostname) &&
      !url.hostname.endsWith(".localhost")
    ) {
      throw new TypeError(
        "Operator login and review require HTTPS or localhost",
      );
    }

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
    if (transport.headers) applyHeaders(headers, transport.headers);
    if (options.headers) applyHeaders(headers, options.headers);
    if (authentication === "native") {
      headers.delete("Authorization");
    } else {
      const operator = transport.token?.startsWith("bfo_");
      if (operator !== (authentication === "operator"))
        throw new TypeError(
          "Use an operator session only with proposal batch and logout methods",
        );
      headers.set("Authorization", `Bearer ${transport.token}`);
    }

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
    if (authentication !== "api") {
      headers.delete("Cookie");
      init.credentials = "omit";
      init.cache = "no-store";
      init.redirect = "error";
    }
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
    const { fetch: fetchImpl } = transport;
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
