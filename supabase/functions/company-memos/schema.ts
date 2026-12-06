const uuid = {type: "string", format: "uuid"};
const positive = {type: "integer", minimum: 1, maximum: 2147483647};
const sectionNames = ["company_product","mandate_fit","team","technology","market_competition","traction","funding",
  "risks","diligence_questions","recommendation"];

function action(op: string, fields: Record<string, unknown>, required: string[] = []) {
  return {type: "object", additionalProperties: false, required: ["op","company_id",...required],
    properties: {op: {const: op}, company_id: uuid, ...fields}};
}

const cursor = {type: "object", additionalProperties: false, required: ["created_at","id"],
  properties: {created_at: {type: "string", format: "date-time"}, id: uuid}};

export const memoSchema = {oneOf: [
  action("list", {cursor}),
  action("evidence", {cursor, query: {type: "string", maxLength: 160}}),
  action("open", {memo_id: uuid, version: positive, history_before_version: positive}, ["memo_id"]),
  action("save", {memo_id: uuid, idempotency_key: uuid, expected_version: {...positive, minimum: 0},
    title: {type: "string", minLength: 1, maxLength: 160, pattern: "\\S"},
    sections: {type: "object", additionalProperties: false,
      properties: Object.fromEntries(sectionNames.map(name => [name,{type: "string", maxLength: 2000}]))},
    claim_ids: {type: "array", items: uuid, uniqueItems: true, maxItems: 40}},
    ["memo_id","idempotency_key","expected_version","title","sections","claim_ids"]),
]};
