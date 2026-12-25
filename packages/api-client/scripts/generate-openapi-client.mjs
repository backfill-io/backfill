#!/usr/bin/env node

// Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

import { spawnSync } from "node:child_process";
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const methodOverrides = {
  applyInvoiceDeposit: "applyPayment",
  changeProposalBatch: "change",
  createOperatorSession: "createSession",
  createProposalBatch: "create",
  deleteOperatorSession: "deleteSession",
  executeProposalBatch: "execute",
  getInvoiceSettlement: "getSettlement",
  getProposalBatch: "get",
  getProposalBatchEvidence: "getEvidence",
  listProposalBatchInbox: "inbox",
  listPendingBankTransactions: "listPending",
  listBankTransactionMatches: "listMatches",
  postInvoiceDraft: "postDraft",
  previewProposalBatch: "preview",
  updateJournalEntryMemo: "updateMemo",
  queryDatasetData: "query",
};

const dirname = path.dirname(fileURLToPath(import.meta.url));
const packageRoot = path.resolve(dirname, "..");
const repoRoot = path.resolve(packageRoot, "../..");
const defaultOutput = path.join(packageRoot, "src/generated/openapi.ts");

const args = parseArgs(process.argv.slice(2));
const spec = await loadSpec(args);
const output = renderClient(spec);
const outputPath = path.resolve(args.output ?? defaultOutput);

if (args.check) {
  const current = await readFile(outputPath, "utf8");

  if (current !== output) {
    console.error(`${path.relative(repoRoot, outputPath)} is out of date.`);
    console.error("Run: pnpm --filter @backfill-io/api-client generate");
    process.exit(1);
  }

  console.log(`${path.relative(repoRoot, outputPath)} is up to date.`);
} else {
  await mkdir(path.dirname(outputPath), { recursive: true });
  await writeFile(outputPath, output);
  console.log(`Generated ${path.relative(repoRoot, outputPath)}`);
}

function parseArgs(argv) {
  const parsed = {
    check: false,
    input: undefined,
    output: undefined,
    url: undefined,
  };

  for (let index = 0; index < argv.length; index += 1) {
    const arg = argv[index];

    if (arg === "--check") {
      parsed.check = true;
    } else if (["--input", "--output", "--url"].includes(arg)) {
      const value = argv[++index];
      if (!value?.trim() || value.startsWith("--")) {
        throw new Error(`${arg} requires a value`);
      }
      parsed[arg.slice(2)] = value;
    } else {
      throw new Error(`Unknown argument: ${arg}`);
    }
  }

  if (parsed.input && parsed.url) {
    throw new Error("Choose only one of --input and --url");
  }
  return parsed;
}

async function loadSpec(options) {
  if (options.input) {
    return JSON.parse(await readFile(options.input, "utf8"));
  }

  if (options.url) {
    const response = await fetch(options.url);
    if (!response.ok)
      throw new Error(`Failed to fetch ${options.url}: ${response.status}`);
    return response.json();
  }

  return loadSpecFromMix();
}

async function loadSpecFromMix() {
  // Keep compiler output separate from the spec, even when Mix logs JSON.
  const directory = await mkdtemp(path.join(tmpdir(), "backfill-openapi-"));
  const output = path.join(directory, "openapi.json");
  const code =
    'File.write!(System.fetch_env!("BACKFILL_OPENAPI_OUTPUT"), Backfill.OpenAPI.spec_json())';
  try {
    const result = spawnSync("mix", ["run", "--no-start", "-e", code], {
      cwd: path.join(repoRoot, "apps/backfill_core"),
      stdio: "inherit",
      env: {
        ...process.env,
        MIX_ENV: process.env.MIX_ENV ?? "test",
        BACKFILL_OPENAPI_OUTPUT: output,
      },
    });
    if (result.error) throw result.error;
    if (result.status !== 0) {
      throw new Error(`mix run failed with ${result.signal ?? result.status}`);
    }
    return JSON.parse(await readFile(output, "utf8"));
  } finally {
    await rm(directory, { recursive: true, force: true });
  }
}

function compare(left, right) {
  return left < right ? -1 : left > right ? 1 : 0;
}

function renderClient(spec) {
  const operations = collectOperations(spec);
  const resources = collectResources(operations);
  const schemas = spec.components?.schemas ?? {};

  return `${header(spec)}

// A named interface lets downstream declarations refer to the empty variant.
// The private symbol keeps "type" in detail usable as a narrowing check.
declare const emptyObject: unique symbol;
export interface EmptyObject {
  readonly [emptyObject]?: never;
}
type NonEmptyArray<T> = [T, ...T[]];
type AtLeastTwo<T> = [T, T, ...T[]];

export interface Components {
  schemas: {
${Object.entries(schemas)
  .sort(([left], [right]) => compare(left, right))
  .map(([name, schema]) => `    ${quoteKey(name)}: ${schemaToType(schema, 4)};`)
  .join("\n")}
  };
}

export type ComponentSchemas = Components["schemas"];

export interface OperationMap {
${operations.map(renderOperationType).join("\n")}
}

export type OperationId = keyof OperationMap;
export type OperationPathParams<K extends OperationId> = OperationMap[K]["pathParams"];
export type OperationQuery<K extends OperationId> = OperationMap[K]["query"];
export type OperationBody<K extends OperationId> = OperationMap[K]["body"];
export type OperationResponse<K extends OperationId> = OperationMap[K]["response"];

// Each canonical operation has exactly one resource method.
export const resourceOperations = {
${renderResources(resources)}
} as const satisfies Record<string, Record<string, OperationId>>;

type ResourceName = keyof typeof resourceOperations;

/** @internal Resource accessors for BackfillApiClient. */
export abstract class GeneratedResources<Groups extends Record<ResourceName, unknown>> {
  protected abstract bindResource<R extends ResourceName>(name: R): Groups[R];

${resources.map(([name]) => `  get ${quoteKey(name)}() { return this.bindResource(${JSON.stringify(name)}); }`).join("\n")}
}

// Keep older call sites working without adding duplicate routes to operations.
export const operationAliases = ${JSON.stringify(
    Object.fromEntries(
      operations
        .filter((operation) => operation.previousId)
        .map((operation) => [operation.previousId, operation.operationId]),
    ),
    null,
    2,
  )} as const satisfies Record<string, OperationId>;

export const operations = {
${operations.map(renderOperationDescriptor).join("\n")}
} as const satisfies {
  [K in OperationId]: {
    method: OperationMap[K]["method"];
    path: OperationMap[K]["path"];
    binary?: true;
    authentication?: "native" | "operator";
    idempotency?: "optional" | "required";
    query?: "optional" | "required";
    body?: "optional" | "required";
  };
};
`;
}

function header(spec) {
  return `// Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only
// Generated from Backfill OpenAPI ${spec.info?.version ?? "unknown"}.
// Do not edit by hand. Run: pnpm --filter @backfill-io/api-client generate
`;
}

function collectOperations(spec) {
  const paths = spec.paths ?? {};
  const operations = [];

  for (const [apiPath, methods] of Object.entries(paths)) {
    for (const [method, operation] of Object.entries(methods)) {
      if (!operation?.operationId) continue;

      const parameters = operation.parameters ?? [];
      const requestSchema =
        operation.requestBody?.content?.["application/json"]?.schema ??
        undefined;
      const responseTypes = successResponseTypes(operation.responses ?? {});

      operations.push({
        method,
        operationId: operation.operationId,
        authentication:
          operation.security?.length === 0
            ? "native"
            : operation.security?.some((scheme) => scheme.OperatorSession)
              ? "operator"
              : undefined,
        previousId: operation["x-backfill-previous-operation-id"],
        deprecated: operation.deprecated,
        path: apiPath,
        pathParams: parameters.filter((parameter) => parameter.in === "path"),
        queryParams: parameters.filter((parameter) => parameter.in === "query"),
        headerParams: parameters.filter(
          (parameter) => parameter.in === "header",
        ),
        requestSchema,
        bodyRequired: operation.requestBody?.required,
        responseType: responseTypes.join(" | ") || "unknown",
        binary:
          responseTypes.length === 1 && responseTypes[0] === "ArrayBuffer",
      });
    }
  }

  return operations.sort((left, right) =>
    compare(left.operationId, right.operationId),
  );
}

function operationKey(operation) {
  const annotation = operation.deprecated ? "  /** @deprecated */\n" : "";
  return `${annotation}  ${quoteKey(operation.operationId)}`;
}

// Resource names follow collection paths. Most method names are the action
// prefix of the operation ID. Reports keep their subject (getBalanceSheet).
function resourceNames({ path, operationId }) {
  const parts = path.replace(/^\/(?:v1\/)?/, "").split("/");
  const collection =
    parts[0] === "bank" ? parts.slice(0, 2).join("_") : parts[0];
  const resource = collection.replace(/_([a-z])/g, (_, c) => c.toUpperCase());
  const plural = resource.charAt(0).toUpperCase() + resource.slice(1);
  const singular = plural.replace(/ies$/, "y").replace(/s$/, "");
  const suffix = [plural, singular].find(
    (name) => operationId.length > name.length && operationId.endsWith(name),
  );
  const method = Object.hasOwn(methodOverrides, operationId)
    ? methodOverrides[operationId]
    : suffix
      ? operationId.slice(0, -suffix.length)
      : operationId;
  return { resource, method };
}

function collectResources(operations) {
  const groups = new Map();
  const ids = new Set();
  for (const operation of operations) {
    const { resource, method } = resourceNames(operation);
    const { operationId } = operation;
    if (ids.has(operationId))
      throw new Error(`Duplicate operation ID: ${operationId}`);
    ids.add(operationId);
    // Keep resource argument order in sync with the client.
    const params = operation.path.match(/\{[^}]+\}/g) ?? [];
    if (
      params.length !== operation.pathParams.length ||
      params.some((param, index) => {
        const expected = ["id", "item_id"][index];
        return (
          !expected ||
          param !== `{${expected}}` ||
          operation.pathParams[index].name !== expected
        );
      })
    )
      throw new Error(
        `Unsupported resource path parameters: ${operation.path}`,
      );
    if (
      [
        "operation",
        "request",
        "send",
        "dispatch",
        "bindResource",
        "resourceRequest",
        "baseUrl",
        "token",
        "defaultHeaders",
        "fetchImpl",
      ].includes(resource) ||
      resource in Object.prototype ||
      method in Object.prototype ||
      !resource ||
      !method
    ) {
      throw new Error(`Invalid resource method: ${resource}.${method}`);
    }
    if (!groups.has(resource)) groups.set(resource, new Map());
    const group = groups.get(resource);
    if (group.has(method))
      throw new Error(`Duplicate resource method: ${resource}.${method}`);
    group.set(method, operation);
  }
  return [...groups].sort(([a], [b]) => compare(a, b));
}

function renderResources(resources) {
  return resources
    .map(([resource, group]) => {
      const methods = [...group]
        .sort(([a], [b]) => compare(a, b))
        .map(([method, operation]) => {
          const doc = operation.deprecated ? "    /** @deprecated */\n" : "";
          return `${doc}    ${quoteKey(method)}: ${JSON.stringify(operation.operationId)},`;
        });
      return `  ${quoteKey(resource)}: {\n${methods.join("\n")}\n  },`;
    })
    .join("\n");
}

function renderOperationDescriptor(operation) {
  const fields = [
    `method: ${JSON.stringify(operation.method.toUpperCase())}`,
    `path: ${JSON.stringify(operation.path)}`,
  ];
  if (operation.binary) fields.push("binary: true");
  if (operation.authentication)
    fields.push(`authentication: "${operation.authentication}"`);
  const key = operation.headerParams.find(
    (param) => param.name?.toLowerCase() === "idempotency-key",
  );
  if (key)
    fields.push(`idempotency: "${key.required ? "required" : "optional"}"`);
  if (operation.queryParams.length)
    fields.push(
      `query: "${operation.queryParams.some((p) => p.required) ? "required" : "optional"}"`,
    );
  if (operation.requestSchema)
    fields.push(`body: "${operation.bodyRequired ? "required" : "optional"}"`);
  return `${operationKey(operation)}: { ${fields.join(", ")} },`;
}

function successResponseTypes(responses) {
  const types = new Set();
  for (const [status, response] of Object.entries(responses)) {
    if (!status.startsWith("2")) continue;
    if (status === "204") types.add("undefined");
    for (const media of Object.values(response.content ?? {})) {
      types.add(
        media.schema?.format === "binary"
          ? "ArrayBuffer"
          : schemaToType(media.schema, 4),
      );
    }
  }
  return [...types];
}

function renderOperationType(operation) {
  const headers = operation.headerParams.length
    ? `\n    headers: ${paramsToType(operation.headerParams, false, 4)};`
    : "";
  const body = operation.requestSchema
    ? schemaToType(operation.requestSchema, 4) +
      (operation.bodyRequired ? "" : " | undefined")
    : "never";

  return `${operationKey(operation)}: {
    method: ${JSON.stringify(operation.method.toUpperCase())};
    path: ${JSON.stringify(operation.path)};
    pathParams: ${paramsToType(operation.pathParams, true, 4)};
    query: ${paramsToType(operation.queryParams, false, 4)};${headers}
    body: ${body};
    response: ${operation.responseType};
  };
`;
}

function paramsToType(parameters, allRequired, indentLevel) {
  if (parameters.length === 0) return "Record<string, never>";

  const indentText = indent(indentLevel);
  const childIndent = indent(indentLevel + 2);
  const fields = parameters
    .map((parameter) => {
      const optional = allRequired || parameter.required ? "" : "?";
      return `${childIndent}${quoteKey(parameter.name)}${optional}: ${schemaToType(
        parameter.schema ?? { type: "string" },
        indentLevel + 2,
      )};`;
    })
    .join("\n");

  return `{\n${fields}\n${indentText}}`;
}

function schemaToType(schema, indentLevel = 0) {
  if (schema === false) return "never";
  if (schema == null || schema === true) return "unknown";
  if (schema.$ref) return refToType(schema.$ref);

  if (schema.allOf) {
    return schema.allOf
      .map((part) => wrapIntersection(schemaToType(part, indentLevel)))
      .join(" & ");
  }

  if (schema.oneOf || schema.anyOf) {
    // A union alone lets callers supply both identifiers. Exclude the
    // alternatives when oneOf is a choice between single required keys.
    const choices = schema.oneOf?.every(
      (part) => Object.keys(part).length === 1 && part.required?.length === 1,
    )
      ? schema.oneOf.map((part) => part.required[0])
      : [];
    const branches = schema.oneOf ?? schema.anyOf;
    const variants = branches.map((part) => {
      // Closed branches must also exclude sibling keys on non-literal inputs.
      if (part.additionalProperties === false && part.properties) {
        const excluded = Object.fromEntries(
          branches.flatMap((branch) =>
            Object.keys(branch.properties ?? {}).map((key) => [key, false]),
          ),
        );
        part = { ...part, properties: { ...excluded, ...part.properties } };
      }
      // A branch can require a property declared only on the parent.
      if (schema.properties && part.required) {
        const inherited = Object.fromEntries(
          part.required.map((name) => [name, schema.properties[name] ?? {}]),
        );
        for (const key of choices) {
          if (!part.required.includes(key)) inherited[key] = false;
        }
        return schemaToType(
          { ...part, properties: { ...inherited, ...part.properties } },
          indentLevel,
        );
      }
      return schemaToType(part, indentLevel);
    });
    const union = [...new Set(variants)].join(" | ");
    return schema.properties
      ? `${objectToType(schema, indentLevel)} & (${union})`
      : union;
  }

  if (schema.enum) {
    return schema.enum.map((value) => JSON.stringify(value)).join(" | ");
  }

  const types = Array.isArray(schema.type) ? schema.type : [schema.type];
  const rendered = types.map((type) =>
    schemaTypeToTypeScript(schema, type, indentLevel),
  );
  return [...new Set(rendered)].join(" | ");
}

function schemaTypeToTypeScript(schema, type, indentLevel) {
  if (!type && (schema.properties || schema.additionalProperties !== undefined))
    return objectToType(schema, indentLevel);

  switch (type) {
    case "null":
      return "null";
    case "array": {
      const items = schemaToType(schema.items ?? {}, indentLevel);
      if (schema.minItems === 1 && schema.maxItems === 1) return `[${items}]`;
      if (schema.minItems === 1) return `NonEmptyArray<${items}>`;
      if (schema.minItems === 2) return `AtLeastTwo<${items}>`;
      return `Array<${items}>`;
    }
    case "boolean":
      return "boolean";
    case "integer":
    case "number":
      return "number";
    case "object":
      return objectToType(schema, indentLevel);
    case "string":
      return "string";
    default:
      return "unknown";
  }
}

function objectToType(schema, indentLevel) {
  if (schema.maxProperties === 0) return "EmptyObject";
  const required = new Set(schema.required ?? []);
  const entries = Object.entries(schema.properties ?? {});

  if (entries.length === 0) {
    if (schema.additionalProperties === false) return "EmptyObject";
    return `Record<string, ${schemaToType(schema.additionalProperties, indentLevel)}>`;
  }

  const indentText = indent(indentLevel);
  const childIndent = indent(indentLevel + 2);
  const fields = entries
    .sort(([left], [right]) => compare(left, right))
    .map(([name, property]) => {
      const optional = required.has(name) ? "" : "?";
      return `${childIndent}${quoteKey(name)}${optional}: ${schemaToType(
        property,
        indentLevel + 2,
      )};`;
    })
    .join("\n");

  const extra =
    schema.additionalProperties === true ? " & Record<string, unknown>" : "";
  return `{\n${fields}\n${indentText}}${extra}`;
}

function refToType(ref) {
  return `ComponentSchemas[${JSON.stringify(ref.replace("#/components/schemas/", ""))}]`;
}

function wrapIntersection(type) {
  return type.includes("\n") || type.includes(" | ") ? `(${type})` : type;
}

function quoteKey(key) {
  return /^[A-Za-z_$][A-Za-z0-9_$]*$/.test(key) ? key : JSON.stringify(key);
}

function indent(level) {
  return " ".repeat(level);
}
