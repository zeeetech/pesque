defmodule Pesque.Repo.Migrations.SpaceSyncRegistrations do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS space_sync_registrations (
      space_did TEXT NOT NULL,
      space_type TEXT NOT NULL,
      skey TEXT NOT NULL,
      syncer_did TEXT NOT NULL,
      notify_endpoint TEXT NOT NULL,
      confirmed_at TEXT,
      last_space_rev TEXT,
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      PRIMARY KEY (space_did, space_type, skey, syncer_did)
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS idx_space_sync_registrations_space
    ON space_sync_registrations (space_did, space_type, skey)
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS space_revoked_credentials (
      jti TEXT PRIMARY KEY,
      space_did TEXT NOT NULL,
      space_type TEXT NOT NULL,
      skey TEXT NOT NULL,
      revoked_at TEXT NOT NULL,
      expires_at TEXT
    )
    """)

    execute("""
    CREATE INDEX IF NOT EXISTS idx_space_sync_credentials_space_peer
    ON space_sync_credentials (space_did, space_type, skey, peer_did)
    """)
  end

  def down do
    execute("DROP INDEX IF EXISTS idx_space_sync_credentials_space_peer")
    execute("DROP TABLE IF EXISTS space_revoked_credentials")
    execute("DROP INDEX IF EXISTS idx_space_sync_registrations_space")
    execute("DROP TABLE IF EXISTS space_sync_registrations")
  end
end
