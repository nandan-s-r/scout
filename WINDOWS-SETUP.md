# Run Scout on this laptop

Double-click **Start Scout.cmd**, then open http://127.0.0.1:5173.

Sign in as **nandan@247vc.in** using your configured password. This account administers the **247VC** workspace.

The web app runs on this laptop and uses the existing **Scout 247VC** Supabase project in Mumbai. Docker and WSL are not required for this setup. The launcher also starts the Python research worker in the background. Keep the laptop awake and connected while it collects research. A healthy worker checks the queue every 30 seconds; connection errors and provider rate limits can delay it. The desk refreshes job states automatically every 10 seconds while visible.

The scoped worker credential is encrypted with Windows DPAPI in `%LOCALAPPDATA%\Scout\worker.xml`. Its observation ledger is `%LOCALAPPDATA%\Scout\observations.sqlite3`. Keep the ledger between restarts to preserve source refresh limits. Neither the worker token nor your password is included in the web build.

Logs are in `.scout-local\logs`. The launcher can be run again to start missing processes. **Operations** shows worker heartbeat and source readiness.

The Windows DNS resolver has been repaired and verified. The first live telecom request collected five companies and 20 cited claims. The three source refresh intervals are preserved across restarts. Company screens may say **partial** when the permitted sources do not establish all investment mandate facts.

The bundled configuration enables three approved PIB listing sources and Tavily Basic web-search leads. To search beyond the listings, enter a Research query, click **Use research query for web search** (or enter separate Public search keywords), then **Run discovery**. Only the public keywords are sent to Tavily. Its key is encrypted at `%LOCALAPPDATA%\Scout\tavily.xml`; the worker verifies the free Researcher allowance at startup. To replace the key through a masked prompt, run `powershell -NoProfile -File scripts\worker-windows.ps1 ConfigureSearch`, then restart the worker.

The December 2026 Tavily budget is capped at 1,000 search credits, with a 100-credit daily window for initial setup day. Review and renew provider budget windows before the next month. Each Basic search uses one credit. Web results appear under **Search leads for review** on the job page. They require independent evidence before becoming qualified company records. No model provider is configured. Missing age, stage, and other mandate evidence remains unknown for analyst review.

## inPASS and PaperQA

In **Companies → a company → Technical proof**, capture patent observations from the official inPASS site and use public paper/PDF links for a PaperQA literature evaluation. The official patent search requires a human CAPTCHA step. Patent application, grant and ownership are recorded separately; generated analysis does not update verified claims or investment decisions.

PaperQA is installed and its backend is deployed. Gemini key creation was deferred, so **Run PaperQA review** stays disabled and Operations shows setup pending. When ready, open **Configure PaperQA.cmd** in this folder. It accepts a masked Gemini key, checks model metadata access, encrypts the key in `%LOCALAPPDATA%\Scout\paperqa.xml`, and restarts the worker. A live generated answer still needs a working Gemini key and model quota. The configured model is `gemini/gemini-3.8-flash`; no key is stored in browser code.

PaperQA reviews can include up to six paper links or captured patent excerpts. Download limits are 3 MiB and the first 12 PDF pages / 24,000 characters per document. Partial coverage and unreadable documents are reported. Generated reviews retain source passages, page labels and links; an analyst can save a review to private company notes. Limits are ten reviews per UTC day and three pending reviews per workspace.

To restart only this Scout worker manually, use `powershell -NoProfile -File scripts\start-windows.ps1 -NoBrowser -RestartWorker`. The script checks the saved process and its workspace before stopping its Python descendants.

The prior empty hosted schema remains in `scout_legacy_20261206`. Upgrade SQL and previous Edge Function sources are saved under `.scout-local\backups`.
