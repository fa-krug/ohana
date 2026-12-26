// For tests on the process-wide database (`db` of "@/lib/db") and the server at its default address:
// makes that database an in-memory one. Import it before anything else: the database opens when
// "@/lib/db" is loaded.

process.env.DATABASE_FILE = ":memory:";
delete process.env.APP_URL;
delete process.env.WEBAUTHN_ORIGIN;
delete process.env.WEBAUTHN_RP_ID;
