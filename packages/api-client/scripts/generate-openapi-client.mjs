#!/usr/bin/env node

// Copyright 2026 Backfill, Inc. SPDX-License-Identifier: AGPL-3.0-only

import { spawnSync } from "node:child_process";
import { mkdir, readFile, writeFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";

const dirname = path.dirname(fileURLToPath(import.meta.url));
const packageRoot = path.resolve(dirname, "..");
const repoRoot = path.resolve(packageRoot, "../..");
const defaultOutput = path.join(packageRoot, "src/generated/openapi.ts");

const args = parseArgs(process.argv.slice(2));
const spec = await loadSpec(args);
const output = renderClient(spec);
const outputPath = path.resolve(packageRoot, args.output ?? defaultOutput);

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
    } else if (arg === "--input") {
      parsed.input = argv[++index];
    } else if (arg === "--output") {
      parsed.output = argv[++index];
    } else if (arg === "--url") {
      parsed.url = argv[++index];
    } else {
      throw new Error(`Unknown argument: ${arg}`);
    }
  }

  return parsed;
}

async function loadSpec(options) {
  if (options.input) {
    return JSON.parse(
      await readFile(path.resolve(repoRoot, options.input), "utf8"),
    );
  }

  if (options.url) {
    const response = await fetch(options.url);
    if (!response.ok)
      throw new Error(`Failed to fetch ${options.url}: ${response.status}`);
    return response.json();
  }

  return loadSpecFromMix();
}

function loadSpecFromMix() {
  const code = "IO.puts(Backfill.OpenAPI.spec_json())";

  const result = spawnSync("mix", ["run", "--no-start", "-e", code], {
    cwd: path.join(repoRoot, "apps/backfill_core"),
    encoding: "utf8",
    maxBuffer: 8 * 1024 * 1024,
    env: { ...process.env, MIX_ENV: process.env.MIX_ENV ?? "test" },
  });

  if (result.status !== 0) {
    process.stderr.write(result.stderr);
    process.stdout.write(result.stdout);
    throw new Error("Failed to build OpenAPI spec with mix run.");
  }

  const start = result.stdout.indexOf("{");
  if (start === -1)
    throw new Error("mix run did not print an OpenAPI JSON object.");

  return JSON.parse(result.stdout.slice(start));
}

function renderClient(spec) {
  const operations = collectOperations(spec);
  const schemas = spec.components?.schemas ?? {};

  return `${header(spec)}

export interface Components {
  schemas: {
${Object.entries(schemas)
  .sort(([left], [right]) => left.localeCompare(right))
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

export const operations = {
${operations
  .map(
    (operation) =>
      `  ${quoteKey(operation.operationId)}: { method: ${JSON.stringify(
        operation.method.toUpperCase(),
      )}, path: ${JSON.stringify(operation.path)}${operation.binary ? ", binary: true" : ""} },`,
  )
  .join("\n")}
} as const satisfies {
  [K in OperationId]: {
    method: OperationMap[K]["method"];
    path: OperationMap[K]["path"];
    binary?: true;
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
    left.operationId.localeCompare(right.operationId),
  );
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

  return `  ${quoteKey(operation.operationId)}: {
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
  if (!schema) return "unknown";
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
    const variants = (schema.oneOf ?? schema.anyOf)
      .map((part) => {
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
      })
      .join(" | ");
    return schema.properties
      ? `${objectToType(schema, indentLevel)} & (${variants})`
      : variants;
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
  if (schema.properties && (!type || type === "object"))
    return objectToType(schema, indentLevel);

  switch (type) {
    case "null":
      return "null";
    case "array":
      if (schema.minItems === 1 && schema.maxItems === 1)
        return `[${schemaToType(schema.items ?? {}, indentLevel)}]`;
      return `Array<${schemaToType(schema.items ?? {}, indentLevel)}>`;
    case "boolean":
      return "boolean";
    case "integer":
    case "number":
      return "number";
    case "object":
      if (schema.maxProperties === 0) return "Record<string, never>";
      if (schema.additionalProperties) {
        return `Record<string, ${schemaToType(schema.additionalProperties, indentLevel)}>`;
      }
      return "Record<string, unknown>";
    case "string":
      return "string";
    default:
      return "unknown";
  }
}

function objectToType(schema, indentLevel) {
  const required = new Set(schema.required ?? []);
  const entries = Object.entries(schema.properties ?? {});

  if (entries.length === 0) return "Record<string, unknown>";

  const indentText = indent(indentLevel);
  const childIndent = indent(indentLevel + 2);
  const fields = entries
    .sort(([left], [right]) => left.localeCompare(right))
    .map(([name, property]) => {
      const optional = required.has(name) ? "" : "?";
      return `${childIndent}${quoteKey(name)}${optional}: ${schemaToType(
        property,
        indentLevel + 2,
      )};`;
    })
    .join("\n");

  return `{\n${fields}\n${indentText}}`;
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
