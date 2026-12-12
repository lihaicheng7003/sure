# What’s different in this Sure fork

[简体中文](README.md) · **English**

This is an independently maintained fork of the Sure personal finance app. The comparison below uses [we-promise/sure at cc4110a](https://github.com/we-promise/sure/tree/cc4110ad661537581521cccb2e7137fa73aa7385) as its upstream reference.

## Alipay and WeChat Pay statement imports

Choose the payment platform under **Imports** and upload its original statement export.

| Platform | File formats | How the importer handles the statement |
| --- | --- | --- |
| Alipay | CSV in UTF-8 or GB18030 | Recognizes current and older column headers, handles partial refunds, and matches a separate refund to its purchase by merchant order number. |
| WeChat Pay | CSV or XLSX | Reads the Excel workbook exported by WeChat and keeps the original payment and its refund as separate entries. |

You can map payment methods to your own accounts. The importer skips failed payments and uses the account, platform and order number to recognize previously imported transactions.

## Purchase pause (preview)

If you have a member or administrator account, enable preview features under **Settings → Preferences**, then open **Plan → Purchase pause**. Each person keeps their own list.

1. When you want to buy something, record the item, expected checkout price and currency. You can also note why you want it. Review it in three days by default, or choose a date.
2. At review, decide to buy, pass or give yourself more time. If you buy the item, you can link an existing expense.
3. The dashboard shows how many items are due and totals the estimated value of purchases you declined this month, by currency. Passing on a pair of headphones priced at CNY 399 adds CNY 399 to that total. Marking them as purchased later removes that amount.

## Transaction calendar (preview)

Enable preview features and switch between list and calendar under **Transactions**. The view keeps the account, category and search filters. Browse a month on desktop or a daily agenda on narrow screens. Select a date to view or edit posted entries. Both the transaction and bill calendars mark today in the family’s time zone.

Calendar totals include amounts excluded from budgets and reports. Tax-advantaged accounts contribute only to the transaction count. When an exchange rate is missing, the calendar identifies the affected currencies.

## AI assistant

- **Transaction review and receipts.** The built-in assistant asks for review before creating, editing, deleting, splitting or unsplitting a transaction. When replacing a split, you see both the parts to remove and the proposed replacements. Reply “confirm” to apply the list and see the results. Within one review, identical purchases appear once when the model omits the idempotency key on a retry. Reusing the original key in a later proposal returns the existing entry.
- **External assistants (MCP).** After obtaining the user’s approval, the client must supply a confirmation flag and an idempotency key to create a transaction. Retrying the same transaction with that key returns the existing entry. [MCP tool guide](docs/hosting/mcp.md)
- **Portfolio analysis.** A holdings query reports each position’s share of its account and its share of all holdings that match the filters. It converts values to the family currency. When an exchange rate is missing, the tool names the affected currencies and reports the convertible holdings as a subtotal.
- **Multi-turn conversations.** With compatible providers such as DeepSeek, Sure saves each round’s tool calls, results and reasoning fields. With a small context window, the assistant loads tools on demand and shortens holdings and transaction lists. It can recover a receipt from saved write results if the model’s final summary is interrupted.
- **Chinese input and mobile chat.** While composing with a Chinese input method, Enter selects a candidate. Press Enter again to send. Focus returns to the text box after sending. When you reopen a long chat on a phone, the message history scrolls separately and the composer stays at the bottom.

## Money display and transaction matching

- On web and mobile, red indicates income, inflows or gains, and green indicates expenses, outflows or losses. Status indicators such as overdue bills and successful actions use their own colors.
- Purchase estimates accept pasted amounts with local thousands and decimal separators and validate the selected currency’s precision, including zero decimal places for JPY, three for KWD and eight for BTC.
- During bank sync, scheduled transactions match against top-level entries. This prevents a single part of a split transaction from being matched as the whole payment.
- If a bank corrects a posting date and the two sides of a confirmed transfer are now more than 30 days apart, Sure keeps the bank dates, notes and fees and flags the match for review.

## Self-hosting and financial model documentation

If the browser restricts clipboard access, copy buttons in Settings try a fallback. If copying still fails, the page shows the text for manual copying.

Hosting settings load Twelve Data usage and plan restrictions separately, so the page can open while the market data service responds. When Logtail is enabled, its HTTP logs redact session cookies, authorization credentials and API keys from request and response headers. [Docker self-hosting guide](docs/hosting/docker.md)

A Chinese-language HTML guide uses Mermaid diagrams to explain transfer matching, balance calculations, multi-currency valuation, budgets and savings goals. Download it and open it in a browser. [Financial domain model and calculations](docs/financial-domain-model.html)

## Origins and license

This fork descends from Maybe Finance through the Sure community project and is maintained independently of Maybe Finance Inc. It is licensed under GNU AGPLv3. [Original Maybe Finance project](https://github.com/maybe-finance/maybe) · [Full license](LICENSE)
