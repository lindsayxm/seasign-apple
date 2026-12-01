import { describe, expect, it } from "vitest";
import { app, openAPIConfig } from "../src/app.ts";

// A spec whose operation names a security scheme that `components` does not
// define is refused by the Swift client generator, so the app cannot build
// (found by task 258 after task 256 deleted the file that registered
// `bearerAuth`).

type Operation = { security?: Record<string, unknown>[] };
type Document = {
  paths: Record<string, Record<string, Operation>>;
  components?: { securitySchemes?: Record<string, unknown> };
};

describe("the spec's security schemes", () => {
  const document = app.getOpenAPIDocument(openAPIConfig) as unknown as Document;

  it("every scheme an operation names is defined in components", () => {
    const defined = Object.keys(document.components?.securitySchemes ?? {});
    const named = new Set<string>();
    for (const methods of Object.values(document.paths)) {
      for (const operation of Object.values(methods)) {
        for (const requirement of operation.security ?? []) {
          for (const name of Object.keys(requirement)) named.add(name);
        }
      }
    }
    expect([...named].sort()).toEqual(["bearerAuth"]);
    expect(defined).toEqual(expect.arrayContaining([...named]));
  });

  it("the sync and account-deletion operations ask for the bearer session", () => {
    expect(document.paths["/v1/sync/sites"]!.get!.security).toEqual([{ bearerAuth: [] }]);
    expect(document.paths["/v1/account"]!.delete!.security).toEqual([{ bearerAuth: [] }]);
  });
});
