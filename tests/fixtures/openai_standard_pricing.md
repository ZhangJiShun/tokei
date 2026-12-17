# Offline stand-in for the public OpenAI price page (hand-made, not copied from anywhere)

All figures are USD. Prices per 1M tokens.

### Standard pricing data (text tokens)

| Model            | Short context input | Short context output | Short context cached input | Short context 30m write | Short context 12h write | Long context input | Long context output | Long context cached input | Long context 30m write | Long context 12h write |
| ---------------- | ------------------- | -------------------- | -------------------------- | ----------------------- | ----------------------- | ------------------ | ------------------- | ------------------------- | ---------------------- | ---------------------- |
| gpt-6-astra      | $10.00              | $50.00               | $1.00                      | $12.50                  | $25.00                  | $20.00             | $75.00              | $2.00                     | $25.00                 | $50.00                 |
| gpt-6.1-sol      | $2.00               | $10.00               | $0.10                      | $2.50                   | $5.00                   | $4.00              | $15.00              | $0.20                     | $5.00                  | $10.00                 |
| gpt-9.1-terra    | $1.00               | $5.00                | $0.05 | $1.25                   | $2.50                   | $2.00              | $7.50               | $0.10                     | $2.50                  | $5.00                  |

Smaller models use a shorter table:

| Model         | Input  | Output | Cached input |
| ------------- | ------ | ------ | ------------ |
| gpt-5.4-mini | $0.75  | $4.50  | $0.075 |

### Batch pricing data (asynchronous)

| Model         | Input  | Output | Cached input |
| ------------- | ------ | ------ | ------------ |
| gpt-9.1-terra | $0.50  | $2.50  | $0.025       |
| gpt-5.4-mini  | $0.375 | $2.25  | $0.0375      |

### Fast pricing data (priority)

| Model         | Input  | Output | Cached input |
| ------------- | ------ | ------ | ------------ |
| gpt-9.1-terra | $2.00  | $10.00 | $0.10        |

Footnote. Short context: ≤272K input tokens. Long context: >272K input tokens.
