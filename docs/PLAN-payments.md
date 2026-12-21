# Real payments with Click and Payme — plan

Status: **built and tested locally, switched off.** Nothing here touches real money until you
sign the merchant contracts, add the keys and flip one setting.

## How a payment works

1. A backer chooses an amount on a donation project and picks **Payme** or **Click**.
2. The site calls `start_payment(...)`. The database writes the donation as
   **"waiting for payment"** (`awaiting_payment`). It is **not** counted yet: the project's
   raised amount and backer count do not change, and only the backer can see it.
3. The site sends the backer to the Payme or Click payment page with the donation number.
4. Payme or Click calls our server (the `payme` / `click` Edge Functions) to check the order,
   reserve it, and then confirm it once the card is charged.
5. Only that confirmation turns the donation into **confirmed**. At that moment, and only then,
   it is added to the raised amount and backer count, and the founder and backer get their
   usual notifications.
6. If the payment fails or is cancelled, the donation becomes **cancelled** and never counts.
   If a paid donation is refunded through Payme or Click, it becomes **refunded** and is taken
   back off the raised amount.

```
start_payment ──▶ awaiting_payment ──(provider confirms)──▶ confirmed ──(provider refund)──▶ refunded
                         │
                         └──(payment failed / cancelled / unpaid for 24 h)──▶ cancelled
```

Payment states we store for each Payme/Click transaction (table `payments`, same numbers Payme uses):
`1` created (waiting for the card), `2` paid, `-1` cancelled before payment, `-2` refunded after payment.

## Safety rules built in

- Only the payment-confirming function can move a donation from "waiting" to "confirmed"
  (a database trigger blocks every other path).
- Waiting payments never count toward the raised amount or backer count.
- Nobody using the website can read the `payments` table (visitors and signed-in users have no
  access at all). Backers see their own waiting donations; founders and other people don't.
- One donation can have only one open payment at a time, so it can't be paid twice.
- Keys are read only from the Edge Functions' secret settings. They are never in the code.
- Payme requests must carry the right password; Click requests must carry a correct MD5 signature.

## What stays simulated

- The setting `real_payments` in `private.settings` is **`false`** by default. While it is
  false, the site works exactly as today: `contribute()` makes a simulated, instantly confirmed
  donation, and `start_payment` refuses with `real_payments_off`.
- When you set it to `true`, real payments open and simulated donations are refused
  (`simulated_payments_off`), so nobody can add fake money on the live site.
- Real payments are for **donation projects only**. Rewards and Musharakah stay "coming soon".

## What you need from Payme (Payme Business)

1. A **web checkout ("веб-касса")** in the Payme Business cabinet. From it you get:
   - **Merchant ID** (the checkout id, 24 characters) — goes into the website's payment link.
   - **Key** (the live password) and **TEST_KEY** (for the Payme sandbox).
2. Tell Payme:
   - **Endpoint URL:** `https://fjhywrgtexzpbwimfhyd.supabase.co/functions/v1/payme`
   - **Account field:** `order_id` (the donation number).
   - Ask their tech support to confirm the login is `Paycom` (we use it by default).
3. Fiscal receipts: Payme may require a receipt with an **IKPU (MXIK) code** for each payment.
   Get the code for "charitable donation / platform service" from the tax service and tell the
   developer; adding it to `CheckPerformTransaction` is a small change.

## What you need from Click

1. A Click merchant contract. You get: **merchant_id**, **service_id**, **SECRET_KEY**
   (and a merchant_user_id, not needed here).
2. Tell Click:
   - **Prepare URL:** `https://fjhywrgtexzpbwimfhyd.supabase.co/functions/v1/click`
   - **Complete URL:** the same address (the function reads `action=0` or `action=1`).

## Steps once you have the keys

1. Merge this branch and apply the migrations (`npm run db:push`). Nothing changes yet:
   real payments are off.
2. In Supabase → Edge Functions → Secrets, add:
   `PAYME_KEY` (start with the TEST_KEY), `CLICK_SECRET_KEY`, `CLICK_SERVICE_ID`.
   Optional: `PAYME_LOGIN` if Payme gives a login other than `Paycom`.
3. Deploy both functions **without JWT checking** (Payme and Click don't send Supabase tokens;
   they are checked by password and signature instead):
   `npx supabase functions deploy payme --no-verify-jwt` and
   `npx supabase functions deploy click --no-verify-jwt`.
4. Run the **Payme sandbox** (test.paycom.uz) against the endpoint with the TEST_KEY. Every check
   should pass. Then replace `PAYME_KEY` with the live key.
5. Ask Click to run their test payments against the URLs.
6. Build the website part (below), then turn real payments on in the SQL editor:
   `update private.settings set value = 'true' where key = 'real_payments';`
7. Make one small real donation with each provider and check it shows as confirmed.

## Website work still to do (not in this branch)

- **Checkout:** when real payments are on, call `start_payment(project, amount, 'payme' | 'click',
anonymous, tip)` instead of `contribute(...)`, then send the backer to:
  - Payme: `https://checkout.paycom.uz/` + base64 of
    `m=MERCHANT_ID;ac.order_id=CONTRIBUTION_ID;a=AMOUNT_IN_TIYIN;l=uz;c=RETURN_URL`
  - Click: `https://my.click.uz/services/pay?service_id=…&merchant_id=…&amount=AMOUNT.00&transaction_param=CONTRIBUTION_ID&return_url=…`
    (`start_payment` returns `contribution_id`, `total_amount` in so'm and `amount_tiyin`.)
    Merchant ID and service ID are public and can live in the website's settings.
- **Return page:** "Thank you, we're waiting for confirmation" that watches the donation until it
  becomes confirmed (or cancelled).
- **My donations:** show `awaiting_payment` as "waiting for payment" and `cancelled` as
  "payment not completed" instead of counting them as given.
- **Before going live, decide refunds for unsuccessful campaigns.** Today, when a donation
  campaign misses its goal, the closing job marks its donations `refunded` (fine for simulated
  money). With real money, someone must actually refund each one through the Payme/Click
  cabinet (which then calls `CancelTransaction` / reversal) — or the rule must change so
  donations are kept. This needs your decision.
- Click asks merchants to reverse a payment through their Merchant API if the service can't be
  delivered after money was taken; that API needs extra keys and is not built yet.

## Edge cases handled

- **Payme 12-hour rule:** a Payme transaction not completed within 12 hours (43 200 000 ms)
  of its creation in Payme is cancelled with reason 4, and `PerformTransaction` /
  repeated `CreateTransaction` answer error -31008.
- **Repeats:** Payme and Click retry when they lose an answer. Every repeat gets the same answer
  as the first time and never counts the money twice.
- **Project closes while someone is paying:** a payment already started can still be completed and
  counts; no new payments can start on a closed project.
- **Unpaid "waiting" donations** with no open payment are cancelled automatically after 24 hours
  (hourly job where pg_cron is available).

## Where the code is

| What                                                              | File                                                      |
| ----------------------------------------------------------------- | --------------------------------------------------------- |
| New donation state                                                | `supabase/migrations/20261221000037_payment_states.sql`   |
| `payments` table, `start_payment`, confirm/cancel logic, security | `supabase/migrations/20261221000038_real_payments.sql`    |
| Payme Merchant API (JSON-RPC)                                     | `supabase/functions/payme/`                               |
| Click SHOP API (Prepare/Complete)                                 | `supabase/functions/click/`                               |
| Tests (no keys needed)                                            | `supabase/tests/payments.test.ts` — run `npm run db:test` |

## Sources (official developer docs)

Payme Business (developer.help.paycom.uz):

- Request / response format and error object: `/protokol-merchant-api/format-zaprosa`, `/protokol-merchant-api/format-otveta`
- Authorization (Basic auth, IP list) and transaction flow: `/protokol-merchant-api/skhema-vzaimodeystviya`
- General errors (-32300, -32700, -32600, -32601, -32504, -32400; HTTP 200 only): `/protokol-merchant-api/obschie-oshibki`, `/protokol-merchant-api/`
- Methods: `/metody-merchant-api/checktransaction` (CheckPerformTransaction), `/metody-merchant-api/createtransaction` (incl. the 12-hour timeout),
  `/metody-merchant-api/performtransaction`, `/metody-merchant-api/canceltransaction`,
  `/metody-merchant-api/checkperformtransaction` (CheckTransaction), `/metody-merchant-api/getstatement`
- Errors, states and cancel reasons: `/metody-merchant-api/oshibki-errors`, `/metody-merchant-api/tipy-dannykh`
- Payment link: `/initsializatsiya-platezhey/otpravka-cheka-po-metodu-get`; sandbox test list: `/pesochnitsa`

Click (docs.click.uz):

- Prepare / Complete parameters and sign_string: `https://docs.click.uz/en/shop-api/requests`
- Error codes: `https://docs.click.uz/en/shop-api/errors`
- Payment link: `https://docs.click.uz/en/click-button`
