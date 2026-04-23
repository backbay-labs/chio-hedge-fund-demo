# Paper-trading against Alpaca

The demo defaults to `--mode=mock` and needs no credentials. To run it against
Alpaca's paper sandbox (real fills, fake money), follow these steps.

## 1. Create a paper account

1. Go to <https://app.alpaca.markets/signup>.
2. Sign up — email, password, no SSN/KYC required for paper.
3. Confirm your email.
4. On the dashboard, switch the mode toggle to **"Paper"** (top-left).

## 2. Issue API keys

1. In the paper dashboard, open **"Your API Keys"** in the right rail.
2. Click **"Generate New Key"**.
3. Copy both values:
   - `APCA-API-KEY-ID` → `ALPACA_API_KEY_ID`
   - `APCA-API-SECRET-KEY` → `ALPACA_API_SECRET_KEY`

Paper keys cannot place live trades. Rotating keys is safe at any time.

## 3. Run the demo

```bash
export ALPACA_API_KEY_ID="PK..."
export ALPACA_API_SECRET_KEY="..."
./scripts/run-demo.sh --mode=paper
```

The demo will hit `https://paper-api.alpaca.markets` (orders) and
`https://data.alpaca.markets` (quotes). Both hosts are on the policy egress
allowlist.

## 4. (Optional) email delivery

`email_receipt` writes a `.eml` file under `./outgoing-emails/` by default. To
also deliver via SMTP set:

```bash
export SMTP_HOST="smtp.example.com"
export SMTP_PORT="587"
export SMTP_USER="you@example.com"
export SMTP_PASS="..."
```

## Live trading

`--mode=live` is intentionally hard-blocked. It refuses to start unless you set
`CHIO_ACCEPT_LIVE_TRADING=1` in addition to the Alpaca live credentials. This
demo is not a wealth-management product. Point the same policy at your own
strategy and broker if you want production use — chio's cap and HITL guards
carry over.
