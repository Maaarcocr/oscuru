// What the server keeps, in D1: every purchase (so each counts once, and a refund can take it
// back) and what each Apple ID has spent. A balance is what was bought, less refunds, less what was
// spent. Amounts are millionths of a US dollar.

export interface Purchase {
  transactionId: string;
  /** The buyer's Apple ID for this app: Apple's appTransactionId. */
  account: string;
  product: string;
  credit: number;
  environment: string;
  /** Milliseconds since 1970. */
  purchasedAt: number;
  refundedAt: number | null;
}

const SCHEMA = [
  `CREATE TABLE IF NOT EXISTS purchases (
    transaction_id TEXT PRIMARY KEY,
    account TEXT NOT NULL,
    product TEXT NOT NULL,
    credit INTEGER NOT NULL,
    environment TEXT NOT NULL,
    purchased_at INTEGER NOT NULL,
    refunded_at INTEGER
  )`,
  "CREATE INDEX IF NOT EXISTS purchases_by_account ON purchases (account)",
  "CREATE TABLE IF NOT EXISTS accounts (id TEXT PRIMARY KEY, spent INTEGER NOT NULL DEFAULT 0, updated_at INTEGER NOT NULL)",
];

// The tables are made by the Worker itself, once per instance: nothing to set up by hand.
let created = false;
async function ready(db: D1Database): Promise<void> {
  if (created) return;
  await db.batch(SCHEMA.map((statement) => db.prepare(statement)));
  created = true;
}

const BALANCE = `SELECT
  (SELECT COALESCE(SUM(credit), 0) FROM purchases WHERE account = ?1 AND refunded_at IS NULL)
  - COALESCE((SELECT spent FROM accounts WHERE id = ?1), 0) AS balance`;

const balanceOf = (rows: D1Result) => Number((rows.results[0] as { balance?: number } | undefined)?.balance ?? 0);

export async function balance(db: D1Database, account: string): Promise<number> {
  await ready(db);
  return balanceOf(await db.prepare(BALANCE).bind(account).run());
}

/** Adds what a request cost to what the account has spent, and returns the balance left. */
export async function charge(db: D1Database, account: string, amount: number): Promise<number> {
  await ready(db);
  const [, rows] = await db.batch([
    db
      .prepare(
        "INSERT INTO accounts (id, spent, updated_at) VALUES (?1, ?2, ?3) ON CONFLICT (id) DO UPDATE SET spent = spent + excluded.spent, updated_at = excluded.updated_at",
      )
      .bind(account, amount, Date.now()),
    db.prepare(BALANCE).bind(account),
  ]);
  return balanceOf(rows);
}

const INSERT = `INSERT INTO purchases (transaction_id, account, product, credit, environment, purchased_at, refunded_at)
  VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)`;

const bound = (db: D1Database, sql: string, purchase: Purchase, refundedAt: number | null) =>
  db
    .prepare(sql)
    .bind(purchase.transactionId, purchase.account, purchase.product, purchase.credit, purchase.environment, purchase.purchasedAt, refundedAt);

/**
 * The credit an Apple ID starts with, so the assistant can be tried before buying: a purchase of
 * Oscuru's own, `start-<account>`, given the first time the server sees a new Apple ID
 * (`giveStartingCredit`). It keeps the amount it was given with, so amounts can be changed and
 * compared. `credits` is the app's credits, a hundred to the US dollar; anything but a positive number
 * gives none. `environment` is the app transaction's: Production for the App Store, Sandbox for TestFlight.
 */
export function startingCredit(account: string, credits: string, environment: string): Purchase {
  const given = Number(credits);
  return {
    transactionId: `start-${account}`,
    account,
    product: "start",
    credit: Number.isFinite(given) && given > 0 ? Math.round(given * 10_000) : 0,
    environment,
    purchasedAt: Date.now(),
    refundedAt: null,
  };
}

/**
 * Gives an Apple ID its starting credit if it is new to Oscuru: nothing bought (or given) and nothing
 * spent. An Apple ID Oscuru already knows gets none, nor a second one.
 */
export async function giveStartingCredit(db: D1Database, credit: Purchase): Promise<void> {
  await ready(db);
  const sql = `INSERT INTO purchases (transaction_id, account, product, credit, environment, purchased_at, refunded_at)
    SELECT ?1, ?2, ?3, ?4, ?5, ?6, ?7
    WHERE NOT EXISTS (SELECT 1 FROM purchases WHERE account = ?2) AND NOT EXISTS (SELECT 1 FROM accounts WHERE id = ?2)
    ON CONFLICT (transaction_id) DO NOTHING`;
  await bound(db, sql, credit, credit.refundedAt).run();
}

/** A purchase counts once, however often it arrives: from the app, again, and from Apple. A refund already recorded stays. */
export async function record(db: D1Database, purchase: Purchase): Promise<void> {
  await ready(db);
  await bound(db, `${INSERT} ON CONFLICT (transaction_id) DO NOTHING`, purchase, purchase.refundedAt).run();
}

/** Apple refunded a purchase (or reversed a refund, with `refundedAt` null). Recorded even if the app never sent it. */
export async function setRefunded(db: D1Database, purchase: Purchase, refundedAt: number | null): Promise<void> {
  await ready(db);
  await bound(db, `${INSERT} ON CONFLICT (transaction_id) DO UPDATE SET refunded_at = excluded.refunded_at`, purchase, refundedAt).run();
}

/** The same for a purchase known only by Apple's transaction ID: one already recorded. */
export async function setRefundedById(db: D1Database, transactionId: string, refundedAt: number | null): Promise<void> {
  await ready(db);
  await db.prepare("UPDATE purchases SET refunded_at = ?1 WHERE transaction_id = ?2").bind(refundedAt, transactionId).run();
}
