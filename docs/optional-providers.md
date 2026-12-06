# Optional web search and model extraction

Scout can collect its enabled public listings with both providers disabled. To use a provider, the operator first checks that the selected account is on a free plan with billing and automatic upgrades disabled. Check the workspace's shared allowance and approved commercial use and data terms. For Groq, also check that the selected model's data controls and output quality are acceptable for the public excerpts it will process. Keep credentials in the worker's secret environment.

| Provider | Worker environment | What leaves Scout | What returns |
| --- | --- | --- | --- |
| Tavily | `TAVILY_API_KEY` and `SCOUT_TAVILY_FREE_ACCOUNT_VERIFIED=1` | The optional **Public search keywords** supplied on a live discovery request | Up to five unique source links with titles on the job detail page |
| Groq | `GROQ_API_KEY`, `SCOUT_GROQ_FREE_ACCOUNT_VERIFIED=1` and `SCOUT_GROQ_MODEL` | Up to 1,500 characters of a public first-party page during researched-profile collection | Up to three candidate quotations for human review |

Tavily uses one Basic search, disables automatic parameter selection and omits generated answers and raw page content. Company attribution requires independent source collection. [Tavily Search](https://docs.tavily.com/documentation/api-reference/endpoint/search)

Groq requires an enabled `company_site` source with `body_allowed`, a matching company domain and `public_model_processing_allowed: true` on that individual source. A page must include the selected company's name in the bounded public excerpt. The fixed prompt can propose product descriptions, demonstrations or pilots, and the worker checks each quote against the stored excerpt. The analyst can inspect the snapshot and review each proposed claim. The supported strict-output model IDs are `openai/gpt-oss-20b` and `openai/gpt-oss-120b`. Set the ID verified for this account. [Groq structured outputs](https://console.groq.com/docs/structured-outputs)

## Budget setup

The trusted database operator creates `usage_budget_windows` for the provider, resource, real allowance period and workspace, using conservative caps within the verified account limits. Keep account allocation coordinated when one provider organisation serves multiple workspaces. Leave unapproved accounts disabled. Recheck limits and account status before renewing a budget window or using a different model.

| Provider | Resource | Meaning |
| --- | --- | --- |
| `tavily` | `search_call` | Basic search credits. Include the app's monthly ceiling and any smaller account limits. |
| `groq` | `model_call` | Request-count budgets, including minute and day windows where applicable. |
| `groq` | `total_tokens` | Aggregate token budgets. Configure for models using aggregate token limits. |

For an account with separate input and output limits, cap the aggregate window at or below the smaller allowance for the same period. For each resource, Scout locks all active, overlapping windows before sending a request. Missing or exhausted windows park the job. Groq rate limits apply at organisation scope. [Groq rate limits](https://console.groq.com/docs/rate-limits)

A confirmed response settles the actual known usage and records the provider request ID when available. An interrupted or unparseable response consumes the conservative reservation. A provider rate-limit response records a workspace-wide cooldown and the requesting job's partial outcome. New attempts during the cooldown enter the queue's waiting state. Keep the private worker cache across restarts so a completed call can replay its exact local output.

## Verify locally

With Scout's local Supabase stack running, execute the integration check from the repository root.

```sh
DOCKER_CONTEXT=default worker/.venv/bin/python tests/integration/provider_stack.py
```

The check provisions an isolated local workspace, signs in, submits both job types, runs the worker, reads the resulting leads and proposed claims, and verifies charges and shared backoff. Both external provider transports are simulated. Live provider uptime, billing settings and model quality still need verification on the account chosen for the pilot.
