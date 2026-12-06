# Live source benchmark, 30 November 2026

A signed-in local Scout analyst submitted a quick-screen discovery for `telecom` with five requested results. The workspace started empty. The worker polled the local Supabase Edge endpoint, reserved one page, retrieved the Ministry of Communications release from the public internet, committed its evidence, and processed all five child research jobs. The pilot used an operator-selected test query. [PIB's C-DOT Samarth release](https://www.pib.gov.in/PressReleasePage.aspx?PRID=2239370&lang=1&reg=3)

| Measurement | Observed |
| --- | --- |
| Source universe | Five named Stage-II selections from Samarth Cohort-II |
| Result names matching that bounded list | 5 of 5, with 5 distinct stored company IDs |
| Evidence | 20 accepted claims, each with a supporting quote found in the stored excerpt |
| Claim fields per company | Published name, programme and cohort, programme sector, selection |
| External use | One HTTP GET of 119,882 bytes. Zero search and model calls. Ledger recorded one uncharged page. |
| Parent worker elapsed time | 1.51 seconds on the development machine |
| Qualification | Five partial child screens. All five had identity under review. India base, incorporation age, current stage, product status and company-specific topic relevance were unknown for all five. |

The source was published on 13 March 2026 and retrieved at 11:34:54 UTC on 30 November. The response SHA-256 was `fb6524ce32bb1902b556ee74414fc01499793a78ca1b977e8e77346cb5367c30`. The registry permits retaining the programme fields and their source attribution. The worker discarded the source body after extraction.

The five names measure recovery from this named list. Investment eligibility, weekly discovery yield, sector-wide recall, founder identity and analyst-reviewed precision require separate evidence. The release describes the programme sector and a historical selection. It does not identify each company's current product or funding stage.

In a separate follow-up on the same date, the analyst promoted Huebits Tech Private Limited from its original cohort assessment. The researched profile retained the telecom query and original research cycle. It reused four saved evidence rows and made zero additional page requests. The job recorded the missing canonical domain, operating base, incorporation, current stage, product and founder evidence. Its resulting classification was **Unresolved identity**. The signed-in browser displayed the persisted plan and those gaps. This follow-up contributes no new company or independent eligibility label to the five-company sample.

## Repeating the measurement

Use a fresh local workspace and submit a live discovery for `telecom`, depth `quick_screen`, target `5`. Copy `config/sources/pib_cdot_samarth_cohort_two.yaml` into a dedicated source directory. Run `scout-worker --sources <directory>` from the worker environment once for the parent and once per queued child. Keep the normal observation cache so the daily refresh interval survives retries. Read the job summary, company profiles and attached source records in the analyst interface. A second attempt during cooldown reports that no refresh was available.

## Approved feed configuration

For a reviewed RSS 2.0 or Atom feed, set `listing_format: rss_atom` on a registry entry with an allowed URL and retention policy. Scout records feed titles, categories and available article URLs as source leads. It does not visit article links. For a reviewed incubator directory whose entry titles are company names, set `listing_format: company_directory_feed` to screen names and categories. These formats were exercised with local input fixtures. No live feed is enabled by default.

## Independent review and scoring

Before inspecting Scout's results, select a source, query and date, then enumerate the complete in-scope list from the original publication in a CSV. Use the columns in `benchmarks/source_manifest.csv`. The supplied manifest covers the five names in the C-DOT Stage-II list. For a new source, assign each distinct expected entity a stable key, record its published name, citation URL and source date, and include entities Scout might miss. A genuine duplicate or alias belongs to the same key. The twenty names in `benchmarks/companies.csv` are the build plan's separate eligibility research roster. Their initial independent labels are in `benchmarks/labels.csv`; all eligibility decisions there are pending.

Once the discovery and its child screens reach terminal states, freeze the current exported profiles for that job's candidates. The command reads Scout's authenticated service and uses the same audited company/profile exports as the web application. Links and claim values follow the source retention decision. The packet is scoped by the discovery job's company identities; it includes their current dossier claims and current classification on the export date. Keep the output in private workspace storage.

For a local workspace, run from the repository root with the worker stack's Docker context selected. Substitute the job ID and the directory holding that workspace's local login:

```sh
python3 scripts/benchmark.py export --local-state .scout-local/cdot-pilot \
  --job 4fb50b35-3ce8-40c9-b863-504e9a6b3701 \
  --manifest benchmarks/source_manifest.csv --out .scout-local/review-cdot
python3 scripts/benchmark.py score .scout-local/review-cdot
```

Profile downloads and benchmark freezes read up to 200 claims per authenticated request. Each continuation checks the caller, selected company, visible screening decision, claim provenance, dates and current source-retention policy. If the dossier changes, the client restarts the download. After three interrupted attempts the benchmark exits before writing a sample. Private journal entries and evidence from other analysts’ private jobs stay out of the export.


For a hosted workspace, pass `--workspace WORKSPACE_UUID` in place of `--local-state` and load `SCOUT_SUPABASE_URL`, `SCOUT_PUBLISHABLE_KEY` and the analyst session's `SCOUT_USER_ACCESS_TOKEN` into the environment. An export requires a new output directory. Scoring reads the saved files offline and checks the frozen sample's checksum. The weekly activity query in `scripts/weekly-review.sql` can help an operator choose a pilot week and quantify weekly output. Benchmark precision uses only companies returned for the specified discovery.

Give an independent reviewer `review_packet.json`, the three review CSVs, and access to original sources. The packet identifies the subject type and ID for each claim so reviewers can distinguish a company, person, legal entity or funding event within the same profile. It omits Scout's qualification predictions. Keep the frozen `sample.json` for scoring. Review each entity as of the date printed in the CSV, including legal or group identity, India base, incorporation and assessed stage. Cite contemporaneous evidence, include the actual review date and explain any conflicts. A source can show a programme selection while leaving company eligibility unresolved.

| Review file | What to enter |
| --- | --- |
| `labels.csv` in the exported packet | Record the legal entity, independent eligibility (`eligible`, `ineligible`, `ambiguous`) and whether the profile combines different entities (`yes`, `no`, `unclear`). |
| `claim_labels.csv` | Compare each statement to its source and entity. Check the proposed `finance`, `founder` or `other` grouping. Set support to `supported`, `unsupported` or `unclear`. Check amount, instrument, unit and event date for financial claims. Verify the individual and their role for founder claims. |
| `source_labels.csv` | Mark every independently listed entity `found`, `missing` or `unclear`. A confirmed match needs its exported Scout company ID and rationale. |

Run `score` again after review. Qualified precision divides independently eligible profiles by definitively adjudicated profiles that Scout marked **Reviewed qualified**. The report includes the reviewed-positive denominator and its coverage. Among exported profiles an independent reviewer labels eligible, it also counts how many Scout qualified, marked outside mandate, or left undecided. The qualification rate for that group includes all three outcomes in its denominator. **Outside mandate** is a negative prediction; the remaining buckets count as abstentions. Dimension coverage counts the six assessment dimensions per exported company that reference evidence. False-merge and unsupported-finance rates divide adjudicated errors by definitive judgements in their respective groups. Claim counts expose outstanding and unclear reviews. Bounded discovery recall uses the declared source universe and is available only after every expected entity has a definitive match decision. A zero denominator produces a null rate.

Scoring the stored C-DOT run on 30 November exported 5 companies and 20 claims. Five of 30 dimensions referenced evidence, zero had a pass or fail decision, and all 5 company classifications abstained. Independent eligibility judgements were available for 0 of 5 profiles. All 20 claim-support judgements, including 5 programme grant-selection claims, remained pending. All 5 source-universe match judgements remained pending. Qualification precision, bounded discovery recall, false-merge rate and unsupported-finance rate are therefore unmeasured in this review packet.
