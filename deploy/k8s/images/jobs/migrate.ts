// Apply drizzle migrations from packages/db/drizzle. Same logic as the
// riptide-migrator Lambda, without the Lambda/Secrets Manager wrapper.
import { drizzle } from 'drizzle-orm/postgres-js'
import { migrate } from 'drizzle-orm/postgres-js/migrator'
import postgres from 'postgres'

const databaseUrl = process.env.DATABASE_URL
if (!databaseUrl) throw new Error('DATABASE_URL is not set')

const migrationsFolder = process.env.MIGRATIONS_FOLDER ?? '/usr/src/app/packages/db/drizzle'
const client = postgres(databaseUrl, { max: 1, onnotice: () => {} })

try {
	console.log(`Applying migrations from ${migrationsFolder}`)
	await migrate(drizzle(client), { migrationsFolder })
	console.log('Migrations complete')
} finally {
	await client.end({ timeout: 5 })
}
