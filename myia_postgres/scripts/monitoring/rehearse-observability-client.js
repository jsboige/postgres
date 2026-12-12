// Client of rehearse-observability-settings.sh.
// It talks ONLY to 127.0.0.1:<port>, the port the rehearsal publishes for its
// throwaway container. Four real connections through the real driver, so that the
// statements travel the way the fleet's client sends them: extended protocol,
// values bound as parameters.
const { Client } = require(process.env.PG_MODULE);

const port = Number(process.argv[2]);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function connect() {
  const c = new Client({
    host: '127.0.0.1',
    port,
    user: 'postgres',
    database: 'postgres',
    connectionTimeoutMillis: 15000,
    statement_timeout: 30000,
  });
  await c.connect();
  return c;
}

(async () => {
  // 1. A session holds a row lock for a few seconds.
  const holder = await connect();
  await holder.query('BEGIN');
  await holder.query({ text: 'UPDATE t SET x=$1 WHERE id=$2', values: ['lockholder', 1] });
  console.log('holder: row lock taken');

  // 2. A writer waits on that row, carrying a value that must never reach the log.
  const writer = await connect();
  await writer.query("SET statement_timeout = '4s'");
  try {
    await writer.query({ text: 'UPDATE t SET x=$1 WHERE id=$2', values: ['VALUE-MUST-NOT-APPEAR', 1] });
    console.log('writer: NOT blocked (unexpected)');
  } catch (e) {
    console.log('writer: ' + e.message);
  }
  await writer.end();

  // 3. A session asks for the whole table (LOCK TABLE is refused outside a
  //    transaction block): it queues behind the holder.
  const locker = await connect();
  await locker.query('BEGIN');
  const lockDone = locker
    .query('LOCK TABLE t IN ACCESS EXCLUSIVE MODE')
    .then(() => console.log('locker: acquired after the release'), (e) => console.log('locker: ' + e.message));
  await sleep(1500);

  // 4. A plain reader is now stuck behind the locker: the pile-up.
  const reader = await connect();
  await reader.query("SET statement_timeout = '4s'");
  try {
    await reader.query({ text: 'SELECT id FROM t WHERE id >= $1', values: [0] });
    console.log('reader: NOT blocked (unexpected)');
  } catch (e) {
    console.log('reader: ' + e.message);
  }
  await reader.end();

  await holder.query('COMMIT');
  console.log('holder: released');
  await holder.end();
  await lockDone;
  await locker.query('COMMIT');
  await locker.end();
})().catch((e) => {
  console.log('client error: ' + e.message);
  process.exit(1);
});
