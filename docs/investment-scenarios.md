# Private priced-equity scenarios

An active analyst or admin can model one investor's position in a company. Enter each amount in units of the same currency. The exit input is the assumed equity value distributable to all shareholders. The model allocates proceeds pro rata on a fully diluted basis at a single price per round. SAFEs, convertible notes, preference waterfalls, debt, pool top-ups, transfers and interim distributions require different models. Gross proceeds and returns apply to this investment before fees, carry and taxes. A fund-level contribution would also require fund economics and size.

## Round and exit arithmetic

Enter both the total primary money raised and the investor's contribution to it. Entry investment must be positive. Enter zero when the investor sits out a later round. Every financing must raise a positive amount and imply a positive pre-money valuation. Up to twelve subsequent rounds run in the order entered.

| Quantity | Formula |
| --- | --- |
| Post-money equity value | Pre-money equity value + total new money |
| Entry ownership | Entry investment / post-money value |
| Retained ownership after dilution, before follow-on | Prior ownership × pre-money value / post-money value |
| Ending ownership after a later financing | Retained ownership + follow-on contribution / post-money value |
| Gross proceeds | Ending ownership × assumed exit equity value |
| Gross MOIC | Gross proceeds / sum of all investor contributions |

These ownership equations assume that the fully diluted pre-round capitalization already accounts for existing securities on the specified basis. A post-money input includes the entire round. [Y Combinator's explanation of priced-round ownership](https://www.ycombinator.com/library/6m-understanding-safes-and-priced-equity-rounds)

For a synthetic INR example, invest 100 in a 200 round at an 800 pre-money valuation on 2024-01-01. The investor owns 10%. On 2024-12-31, contribute 150 to a 500 round at 2,000 pre-money. The old shares retain 8%, and the follow-on adds 6%. An equity exit of 5,000 on 2025-12-31 yields 700 gross proceeds on 250 invested, 2.8× MOIC and 100% annual dated IRR.

## Dates and precision

The dated IRR solves for an annual rate that discounts the signed cash flows to zero, using actual calendar days divided by 365. Contributions are outflows and gross exit proceeds are the terminal inflow. Same-day contributions are netted against terminal proceeds. A leap day counts as an actual day. For example, 2024-01-01 to 2025-01-01 contributes 366/365 years to the exponent. A dilution-only round has no cash flow and can omit its date. Supplied dates from 1900 through 2199 must be in chronological order. [Microsoft's XIRR convention](https://support.microsoft.com/en-us/excel/functions/xirr-function)

The model admits only contributions before the final distribution. With at least one earlier outflow and a positive net terminal inflow, the future value of the earlier contributions increases strictly with the annual growth factor, so there is exactly one root. Multiple sign changes and interim distributions are outside this instrument model. The server checks the following conditions in order.

| Condition | IRR status |
| --- | --- |
| Zero gross proceeds | `no_positive_terminal_flow` |
| Missing exit date or date for a nonzero contribution | `missing_cash_flow_dates` |
| Exit proceeds less than or equal to same-day contributions | `no_positive_terminal_flow` |
| All contributions occur on the exit day | `no_elapsed_investment` |
| Unique root lies outside the annual growth-factor interval [10⁻¹², 10¹²] | `outside_precision` |
| Unique root within that interval | `calculated` |

Only `calculated` includes a dated IRR. A total loss still reports zero MOIC and proceeds. The solver uses decimal logarithms and bounded bisection.

Inputs are decimal strings with up to 18 integer digits and six decimal places. The server represents amounts in integer millionths and carries ownership as an exact fraction through every round. Monetary outputs round to six decimals and proportions, MOIC and IRR to twelve. Halfway decimal values round away from zero. Outputs omit trailing zeros. An ownership fraction tiny enough to display as zero can still produce nonzero proceeds. These are modeling units, independent of cash-settlement minor units. [PostgreSQL numeric arithmetic and rounding](https://www.postgresql.org/docs/17/functions-math.html)

Choose an ordinary three-letter currency code from ISO 4217. Model version 1 uses the SIX List One publication dated 2026-09-17 and excludes fund codes, metals and special accounting codes. Each scenario uses a single denomination throughout. [SIX currency codes and List One](https://www.six-group.com/en/products-services/financial-information/market-reference-data/data-standards.html)

## Ownership and revision history

Preview calculates on the server. Save stores the exact assumptions, title, versioned model result and currency in an author-only revision tied to the company. The research and qualification workflows read their own sourced records. Replaying the same save returns its original revision. A conflicting edit requires reloading the latest revision. A former author with an active viewer membership can read their history. Revoked workspace membership removes access.
