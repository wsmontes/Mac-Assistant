import Foundation

/// The manifest format, published as JSON Schema so that people and agents can validate against it.
public enum ExtensionSchema {
    public static let version = 1

    public static let json = #"""
    {
      "$schema": "https://json-schema.org/draft/2020-12/schema",
      "$id": "https://github.com/wsmontes/Mac-Assistant/extension.schema.json",
      "title": "Mac Assistant extension manifest",
      "type": "object",
      "required": ["schema", "id", "name", "version"],
      "additionalProperties": false,
      "properties": {
        "$schema": { "type": "string" },
        "schema": { "const": 1, "description": "Manifest format version." },
        "id": { "type": "string", "pattern": "^[a-z][a-z0-9-]{1,39}$", "description": "Folder name too. Lowercase letters, digits and hyphens." },
        "name": { "type": "string", "minLength": 1, "maxLength": 60 },
        "version": { "type": "string", "pattern": "^\\d+\\.\\d+\\.\\d+$" },
        "description": { "type": "string", "maxLength": 300 },
        "sandbox": { "type": "boolean", "description": "Run the tools in the system's sandbox: network only when permissions.network names hosts, writing only in the data folder and permissions.folders." },
        "icon": { "type": "string", "description": "An SF Symbol name, for example \"checklist\"." },
        "permissions": {
          "type": "object",
          "additionalProperties": false,
          "description": "What the extension may do. The user approves these once.",
          "properties": {
            "folders": { "type": "array", "items": { "type": "string", "minLength": 1 }, "maxItems": 20, "description": "Folders the windows may read and write, for example \"~/Documents/Invoices\"." },
            "network": { "type": "array", "items": { "type": "string", "pattern": "^[a-z0-9.-]+$" }, "maxItems": 20, "description": "Hostnames reachable over https, for example \"api.github.com\"." },
            "scripts": { "type": "boolean", "description": "Allow the extension's own tools (scripts) to run." },
            "notifications": { "type": "boolean" }
          }
        },
        "windows": {
          "type": "array",
          "maxItems": 10,
          "items": {
            "type": "object",
            "required": ["id", "title", "entry"],
            "additionalProperties": false,
            "properties": {
              "id": { "type": "string", "pattern": "^[a-z][a-z0-9-]{0,39}$" },
              "title": { "type": "string", "minLength": 1, "maxLength": 80 },
              "entry": { "type": "string", "minLength": 1, "description": "HTML file inside the extension folder." },
              "width": { "type": "integer", "minimum": 240, "maximum": 3000 },
              "height": { "type": "integer", "minimum": 160, "maximum": 3000 },
              "resizable": { "type": "boolean" }
            }
          }
        },
        "tools": {
          "type": "array",
          "maxItems": 30,
          "items": {
            "type": "object",
            "required": ["name", "description", "command"],
            "additionalProperties": false,
            "properties": {
              "name": { "type": "string", "pattern": "^[a-z][a-z0-9_]{1,39}$" },
              "description": { "type": "string", "minLength": 1, "maxLength": 300 },
              "command": { "type": "array", "minItems": 1, "items": { "type": "string" }, "description": "Program and arguments, run inside the extension folder. Reads JSON on stdin and writes JSON on stdout." },
              "inputSchema": { "type": "object", "description": "JSON Schema of the input." },
              "timeoutSeconds": { "type": "integer", "minimum": 1, "maximum": 600 }
            }
          }
        },
        "automations": {
          "type": "array",
          "maxItems": 30,
          "items": {
            "type": "object",
            "required": ["id", "name", "steps"],
            "additionalProperties": false,
            "properties": {
              "id": { "type": "string", "pattern": "^[a-z][a-z0-9-]{0,39}$" },
              "name": { "type": "string", "minLength": 1, "maxLength": 80 },
              "description": { "type": "string", "maxLength": 300 },
              "inputSchema": { "type": "object", "description": "JSON Schema of the input the automation is run with." },
              "batch": {
                "type": "object",
                "required": ["folder"],
                "additionalProperties": false,
                "properties": {
                  "folder": { "type": "string", "minLength": 1, "description": "Folder walked recursively, for example \"{{input.folder}}\"." },
                  "extensions": { "type": "array", "items": { "type": "string", "pattern": "^[a-z0-9]+$" } }
                }
              },
              "steps": {
                "type": "array",
                "minItems": 1,
                "maxItems": 50,
                "items": {
                  "type": "object",
                  "required": ["id", "tool"],
                  "additionalProperties": false,
                  "properties": {
                    "id": { "type": "string", "pattern": "^[a-z][a-z0-9_]{0,39}$" },
                    "tool": { "type": "string", "description": "A tool of this extension, \"extension-id/tool\", or \"app/tool\" for material_save, material_update, material_read, memory_recall, notify_user and speak." },
                    "input": { "description": "JSON given to the tool. Strings may use {{input.x}}, {{item.path}}, {{item.name}} and {{steps.ID.field}}." },
                    "continueOnError": { "type": "boolean" }
                  }
                }
              }
            }
          }
        }
      }
    }
    """#

    public static var value: JSONValue {
        (try? JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))) ?? .null
    }
}
