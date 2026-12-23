defmodule Pesque.Repo.Migrations.CreateSpaces do
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE IF NOT EXISTS spaces (
      space_did TEXT NOT NULL,
      space_type TEXT NOT NULL,
      skey TEXT NOT NULL,
      policy_cbor BLOB NOT NULL,
      allowed_apps TEXT,
      space_rev TEXT,
      deleted_at TEXT,
      created_at TEXT NOT NULL,
      updated_at TEXT NOT NULL,
      PRIMARY KEY (space_did, space_type, skey)
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS space_members (
      space_did TEXT NOT NULL,
      space_type TEXT NOT NULL,
      skey TEXT NOT NULL,
      member_did TEXT NOT NULL,
      can_read INTEGER NOT NULL DEFAULT 0,
      can_write INTEGER NOT NULL DEFAULT 0,
      added_at TEXT NOT NULL,
      PRIMARY KEY (space_did, space_type, skey, member_did)
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS space_writers (
      space_did TEXT NOT NULL,
      space_type TEXT NOT NULL,
      skey TEXT NOT NULL,
      writer_did TEXT NOT NULL,
      rev TEXT NOT NULL,
      space_rev TEXT,
      commit_cid TEXT NOT NULL,
      commit_cbor BLOB NOT NULL,
      lthash BLOB NOT NULL,
      removed_at TEXT,
      updated_at TEXT NOT NULL,
      PRIMARY KEY (space_did, space_type, skey, writer_did)
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS space_records (
      space_did TEXT NOT NULL,
      space_type TEXT NOT NULL,
      skey TEXT NOT NULL,
      writer_did TEXT NOT NULL,
      collection TEXT NOT NULL,
      rkey TEXT NOT NULL,
      cid TEXT NOT NULL,
      value_cbor BLOB NOT NULL,
      rev TEXT NOT NULL,
      created_at TEXT NOT NULL,
      PRIMARY KEY (space_did, space_type, skey, writer_did, collection, rkey)
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_space_records_list ON space_records (space_did, space_type, skey, collection, rkey)")

    execute("""
    CREATE TABLE IF NOT EXISTS space_record_blobs (
      space_did TEXT NOT NULL,
      space_type TEXT NOT NULL,
      skey TEXT NOT NULL,
      writer_did TEXT NOT NULL,
      collection TEXT NOT NULL,
      rkey TEXT NOT NULL,
      cid TEXT NOT NULL,
      PRIMARY KEY (space_did, space_type, skey, writer_did, collection, rkey, cid)
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_space_record_blobs_cid ON space_record_blobs (writer_did, cid)")

    execute("""
    CREATE TABLE IF NOT EXISTS space_ops (
      seq INTEGER PRIMARY KEY AUTOINCREMENT,
      space_did TEXT NOT NULL,
      space_type TEXT NOT NULL,
      skey TEXT NOT NULL,
      writer_did TEXT NOT NULL,
      rev TEXT NOT NULL,
      idx INTEGER NOT NULL DEFAULT 0,
      action TEXT NOT NULL,
      collection TEXT NOT NULL,
      rkey TEXT NOT NULL,
      cid TEXT,
      record_cbor BLOB,
      created_at TEXT NOT NULL
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_space_ops_space_writer_seq ON space_ops (space_did, space_type, skey, writer_did, seq)")

    execute("""
    CREATE TABLE IF NOT EXISTS space_sync_credentials (
      id TEXT PRIMARY KEY,
      space_did TEXT NOT NULL,
      space_type TEXT NOT NULL,
      skey TEXT NOT NULL,
      peer_did TEXT NOT NULL,
      direction TEXT NOT NULL,
      hpke_enc BLOB NOT NULL,
      mac_key BLOB NOT NULL,
      expires_at TEXT,
      revoked_at TEXT,
      created_at TEXT NOT NULL
    )
    """)

    execute("""
    CREATE TABLE IF NOT EXISTS space_notifications (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      target_pds TEXT NOT NULL,
      endpoint TEXT NOT NULL,
      payload_json TEXT NOT NULL,
      attempts INTEGER NOT NULL DEFAULT 0,
      next_at TEXT NOT NULL,
      last_error TEXT,
      created_at TEXT NOT NULL
    )
    """)

    execute("CREATE INDEX IF NOT EXISTS idx_space_notifications_due ON space_notifications (next_at)")
  end

  def down do
    execute("DROP TABLE IF EXISTS space_notifications")
    execute("DROP TABLE IF EXISTS space_sync_credentials")
    execute("DROP TABLE IF EXISTS space_ops")
    execute("DROP TABLE IF EXISTS space_record_blobs")
    execute("DROP TABLE IF EXISTS space_records")
    execute("DROP TABLE IF EXISTS space_writers")
    execute("DROP TABLE IF EXISTS space_members")
    execute("DROP TABLE IF EXISTS spaces")
  end
end
