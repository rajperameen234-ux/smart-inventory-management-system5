import postgres from "npm:postgres@3.4.10";

type Sql = ReturnType<typeof postgres>;

const clients = new Map<string, Sql>();

/**
 * One small pool per Edge Function instance. Supavisor transaction mode does
 * not support prepared statements, so `prepare` is disabled. The dedicated
 * login roles already enforce read-only/write boundaries in Postgres.
 */
export function getDb(envName: string): Sql {
  const existing = clients.get(envName);

  if (existing) return existing;

  const url = Deno.env.get(envName)?.trim();

  if (!url) {
    throw new Error(`Missing database secret: ${envName}`);
  }

  const client = postgres(url, {
    prepare: false,
    max: 1,
    idle_timeout: 5,
    connect_timeout: 10,
  });

  clients.set(envName, client);

  return client;
}
