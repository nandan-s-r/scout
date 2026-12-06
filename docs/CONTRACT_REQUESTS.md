# Worker contract requests

## Resolved in v1.0.1

An HTTP 200 response can contain no usable text. The worker requested a separate extraction status and shared fixture. Contract commit `5568491` supplies both. The worker now emits `fetch_status="ok"` with `extraction_status="no_usable_text"` and preserves the original retrieval timestamp on cache reads.
