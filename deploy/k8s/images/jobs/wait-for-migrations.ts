// Init container: wait until the database has every migration this release ships.
// drizzle records each applied migration in drizzle.__drizzle_migrations with
// created_at = the journal entry's `when`, so the newest journal entry must be present.
import { readFileSync } from 'node:fs'

import postgres from 'postgres'

const databaseUrl = process.env.DATABASE_URL
if (!databaseUrl) throw new Error('DATABASE_URL is not set')

const migrationsFolder = process.env.MIGRATIONS_FOLDER ?? '/usr/src/app/packages/db/drizzle'
const journal = JSON.parse(readFileSync(`${migrationsFolder}/meta/_journal.json`, 'utf8')) as {
	entries: { when: number; tag: string }[]
}
const latest = journal.entries.at(-1)
if (!latest) process.exit(0)

const timeoutMs = Number(process.env.WAIT_FOR_MIGRATIONS_TIMEOUT_MS ?? 15 * 60_000)
const deadline = Date.now() + timeoutMs
const sql = postgres(databaseUrl, { max: 1, onnotice: () => {} })

try {
	for (;;) {
		try {
			const rows = await sql`select max(created_at)::text as last from drizzle.__drizzle_migrations`
			const last = Number(rows[0]?.last ?? 0)
			if (last >= latest.when) {
				console.log(`Database has migration ${latest.tag}`)
				break
			}
			console.log(`Waiting for migration ${latest.tag} (database is at ${last || 'none'})`)
		} catch (error) {
			console.log(`Waiting for database / migrations table: ${(error as Error).message}`)
		}
		if (Date.now() > deadline) {
			console.error(`Timed out waiting for migration ${latest.tag}`)
			process.exit(1)
		}
		await Bun.sleep(5000)
	}
} finally {
	await sql.end({ timeout: 5 })
}
