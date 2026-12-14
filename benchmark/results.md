# Benchmark Results (opencode/nemotron-3.5-lightning-free)

| Task | Bare (Held-out) | Bare Time | Mulatu (Held-out) | Mulatu Time | Mulatu Attempts |
| :--- | :---: | :---: | :---: | :---: | :---: |
| `01-py-paginate` | PASS | 45s | PASS | 94s | 0 |
| `02-py-ratelimit` | PASS | 35s | PASS | 81s | 0 |
| `03-go-envparse` | PASS | 154s | FAIL (failed:role-violation:spec) | 162s | 0 |
| `04-go-backoff` | PASS | 75s | PASS | 156s | 1 |
| `05-js-safepath` | FAIL | 77s | FAIL (failed:role-violation:impl) | 485s | 3 |
