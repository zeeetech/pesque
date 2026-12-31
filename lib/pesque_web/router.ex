defmodule PesqueWeb.Router do
  use Phoenix.Router

  scope "/xrpc", PesqueWeb.Xrpc do
    get "/_health", HealthController, :show
  end

  # Caddy's on-demand TLS consults this before issuing any certificate under
  # the wildcard, so it has to be public and cheap: a name is allowed because
  # an account row says so, which is the same fact resolveHandle already
  # publishes, and the read budget is the whole cost of one indexed lookup.
  scope "/xrpc", PesqueWeb.Xrpc do
    pipe_through :read_limits

    get "/_tls-check", TlsCheckController, :show
  end

  # Routes are compiled, mode is configured at boot, so a multi server
  # carries the single routes too and the controller decides.
  scope "/", PesqueWeb.Xrpc do
    get "/.well-known/did.json", IdentityController, :did_document
    get "/.well-known/atproto-did", IdentityController, :atproto_did
    get "/user/:username/did.json", IdentityController, :user_did_document
  end

  scope "/xrpc", PesqueWeb.Xrpc do
    get "/com.atproto.identity.resolveHandle", IdentityController, :resolve_handle
    get "/com.atproto.server.checkAccountStatus", SessionController, :check_account_status
  end

  # What the spec puts a limit on, and what it chose. Sessions are the ones a
  # stranger can reach without an account, so they get the tight number; reads
  # are what a feed polls, so they get the loose one.
  pipeline :session_limits do
    plug PesqueWeb.Plugs.RateLimit, bucket: :session, limit: 100, window: 3_600_000
  end

  pipeline :read_limits do
    plug PesqueWeb.Plugs.RateLimit, bucket: :read, limit: 3_000, window: 300_000
  end

  pipeline :firehose_limits do
    plug PesqueWeb.Plugs.RateLimit,
      bucket: :firehose,
      limit: &Pesque.firehose_connection_rate_limit/0,
      window: 60_000

    plug PesqueWeb.Plugs.FirehoseConnections
  end

  # Signup is the one page a stranger can make the server work through: the
  # POST runs argon2 and mints an identity, and a closed server's signups are
  # paced by invite codes anyway. A bucket of its own keeps it off the read
  # budget, which is sized for polls rather than for account creation.
  pipeline :signup_limits do
    plug PesqueWeb.Plugs.RateLimit, bucket: :signup, limit: 30, window: 3_600_000
  end

  # A move makes the server read a whole repo off someone else's server and
  # write it here, so it must not share the read budget: a budget sized for
  # polls is not a budget for minutes of pulling and storing. It takes a
  # bucket of its own rather than signup's, whose pace invite codes set.
  pipeline :migrate_limits do
    plug PesqueWeb.Plugs.RateLimit, bucket: :migrate, limit: 30, window: 3_600_000
  end

  # Browser authentication is reachable without an account, so it gets its own
  # bucket. A sign-in attempt spends argon2, and recovery mints a token, so a
  # budget sized for page reads is not the right one for either.
  pipeline :account_auth_limits do
    plug PesqueWeb.Plugs.RateLimit, bucket: :account_auth, limit: 30, window: 3_600_000
  end

  pipeline :account_browser do
    plug PesqueWeb.Plugs.AccountSession
  end

  pipeline :account_required do
    plug PesqueWeb.Plugs.AccountSession
    plug PesqueWeb.Plugs.RequireAccount
  end

  # The spec puts no limit on writes, so this number is ours: a write is the
  # expensive request on this server (MST rebuild, a signature, an fsync, and
  # SQLite's single writer lock held for the lot), the one a client loop can
  # turn into a stall for everyone else. The address limit runs before auth so
  # a flood is refused before it costs a token verification. The account limit
  # runs in the controller after Auth, when the DID is available.
  pipeline :write_limits do
    plug PesqueWeb.Plugs.RateLimit,
      bucket: :write,
      limit: 600,
      window: 300_000,
      scope: :address
  end

  # A proxied call is a read the entryway makes on the account's behalf, so it
  # gets the read budget. It runs before the auth plug like every other limit.
  pipeline :proxy_limits do
    plug PesqueWeb.Plugs.RateLimit, bucket: :proxy, limit: 3_000, window: 300_000
  end

  scope "/xrpc", PesqueWeb.Xrpc do
    pipe_through :session_limits

    post "/com.atproto.server.createAccount", SessionController, :create_account
    post "/com.atproto.server.createSession", SessionController, :create_session
    post "/com.atproto.server.refreshSession", SessionController, :refresh_session
    post "/com.atproto.server.deleteSession", SessionController, :delete_session

    # The password reset flow is the one session endpoint a caller reaches
    # without a credential at all, so it takes the tight, unauthenticated
    # budget alongside the session verbs it belongs with. requestPasswordReset
    # is a no-op against an unknown address; resetPassword spends a code the
    # request logged.
    post "/com.atproto.server.requestPasswordReset", SessionController, :request_password_reset
    post "/com.atproto.server.resetPassword", SessionController, :reset_password
  end

  # Every client asks this one first, so it answers without a rate limit of its
  # own and without a token: a client that cannot learn the server's DID cannot
  # get far enough to be worth limiting.
  scope "/xrpc", PesqueWeb.Xrpc do
    get "/com.atproto.server.describeServer", SessionController, :describe_server
  end

  scope "/xrpc", PesqueWeb.Xrpc do
    get "/com.atproto.server.getSession", SessionController, :get_session
  end

  # Invite codes are read from the account's own rows, so they take the read
  # budget rather than the write budget the rest of the account surface uses.
  scope "/xrpc", PesqueWeb.Xrpc do
    pipe_through :read_limits

    get "/com.atproto.server.getAccountInviteCodes",
        SessionController,
        :get_account_invite_codes
  end

  scope "/xrpc", PesqueWeb.Xrpc do
    get "/com.atproto.server.getServiceAuth", SessionController, :get_service_auth
  end

  # Identity management is identity permission, not the transition scope: an
  # app password can write records but cannot move the identity behind them.
  # This one also mints the account's rotation key on the first ask, so it is
  # behind the token rather than public.
  scope "/xrpc", PesqueWeb.Xrpc do
    get "/com.atproto.identity.getRecommendedDidCredentials",
        IdentityController,
        :get_recommended_did_credentials
  end

  # listMissingBlobs walks every record of the account to find the blob refs,
  # so it is a read that costs like a repo listing rather than like a session
  # lookup, and it gets the read budget on top of the token. What it answers
  # is public data, so any valid token reaches it.
  scope "/xrpc", PesqueWeb.Xrpc do
    pipe_through :read_limits

    get "/com.atproto.repo.listMissingBlobs", RepoController, :list_missing_blobs
  end

  # Account management and email changes are write paths like any other, and
  # deleteAccount is the expensive one: it verifies a password with argon2. The
  # permit in Accounts caps the memory, not the rate, so without a limit of its
  # own this scope is the cheapest 64 MiB a token holder can spend. The window
  # matches :write_limits so the two write scopes read as one policy.
  scope "/xrpc", PesqueWeb.Xrpc do
    pipe_through :write_limits

    post "/com.atproto.server.requestAccountDelete", SessionController, :request_account_delete
    post "/com.atproto.server.deleteAccount", SessionController, :delete_account
    post "/com.atproto.server.deactivateAccount", SessionController, :deactivate_account
    post "/com.atproto.server.activateAccount", SessionController, :activate_account
    post "/com.atproto.server.reserveKemKey", SessionController, :reserve_kem_key

    # An email change writes the account row, and both request endpoints mint a
    # code, so the email pair shares this scope's budget.
    post "/com.atproto.server.requestEmailConfirmation",
         SessionController,
         :request_email_confirmation

    post "/com.atproto.server.confirmEmail", SessionController, :confirm_email
    post "/com.atproto.server.requestEmailUpdate", SessionController, :request_email_update
    post "/com.atproto.server.updateEmail", SessionController, :update_email
  end

  # The handle is the one identity attribute a granular client can ask for;
  # the operations below can change keys and services, which is the whole
  # identity and nothing narrower.
  scope "/xrpc", PesqueWeb.Xrpc do
    pipe_through :write_limits

    post "/com.atproto.identity.updateHandle", IdentityController, :update_handle
  end

  scope "/xrpc", PesqueWeb.Xrpc do
    pipe_through :write_limits

    post "/com.atproto.identity.submitPlcOperation", IdentityController, :submit_plc_operation

    # The moving-out half of the same story: this server holds the rotation
    # key, so it is the one that signs the operation carrying the account's
    # next credentials, gated on the code request above hands out. Signing or
    # submitting an operation can change keys and services, not just the
    # handle, so both take the whole identity and nothing narrower.
    post "/com.atproto.identity.requestPlcOperationSignature",
         IdentityController,
         :request_plc_operation_signature

    post "/com.atproto.identity.signPlcOperation", IdentityController, :sign_plc_operation
  end

  # The controller checks account-management auth and rate limits before Admin,
  # because on this server it is also the operator's endpoint rather than an
  # account's.
  scope "/xrpc", PesqueWeb.Xrpc do
    pipe_through :write_limits

    post "/com.atproto.server.createInviteCodes", SessionController, :create_invite_codes
  end

  # App passwords. Creating one takes the account password itself (:full_session),
  # because a credential that outlives the session that made it is the one thing
  # no permission in the grammar names; listing and revoking are management, so a
  # privileged app password reaches them and a plain one does not. OAuth tokens
  # are refused on all three: an OAuth session is managed in the OAuth surface,
  # not here.
  scope "/xrpc", PesqueWeb.Xrpc do
    pipe_through :write_limits

    post "/com.atproto.server.createAppPassword", SessionController, :create_app_password
  end

  scope "/xrpc", PesqueWeb.Xrpc do
    pipe_through :read_limits

    get "/com.atproto.server.listAppPasswords", SessionController, :list_app_passwords
  end

  scope "/xrpc", PesqueWeb.Xrpc do
    pipe_through :write_limits

    post "/com.atproto.server.revokeAppPassword", SessionController, :revoke_app_password
  end

  scope "/xrpc", PesqueWeb.Xrpc do
    pipe_through :read_limits

    # A signup helper a stranger calls before it has an account, so it takes the
    # read budget rather than a token. The answer is public state: whether a
    # handle is free, which listRepos already tells anyone.
    get "/com.atproto.temp.checkHandleAvailability",
        TempController,
        :check_handle_availability

    get "/com.atproto.repo.getRecord", RepoController, :get_record
    get "/com.atproto.repo.listRecords", RepoController, :list_records
    get "/com.atproto.repo.describeRepo", RepoController, :describe_repo
    get "/com.atproto.sync.getRepo", SyncController, :get_repo
    get "/com.atproto.sync.getLatestCommit", SyncController, :get_latest_commit
    get "/com.atproto.sync.getBlob", SyncController, :get_blob
    get "/com.atproto.sync.getBlocks", SyncController, :get_blocks
    get "/com.atproto.sync.getRecord", SyncController, :get_record
    get "/com.atproto.sync.getRepoStatus", SyncController, :get_repo_status
    get "/com.atproto.sync.listRepos", SyncController, :list_repos
    get "/com.atproto.sync.listReposByCollection", SyncController, :list_repos_by_collection
    get "/com.atproto.sync.listBlobs", SyncController, :list_blobs
  end

  scope "/xrpc", PesqueWeb.Xrpc do
    pipe_through :firehose_limits

    get "/com.atproto.sync.subscribeRepos", FirehoseController, :upgrade
  end

  scope "/xrpc", PesqueWeb.Xrpc do
    pipe_through :write_limits

    post "/com.atproto.repo.applyWrites", RepoController, :apply_writes
  end

  scope "/xrpc", PesqueWeb.Xrpc do
    pipe_through :write_limits

    post "/com.atproto.repo.createRecord", RepoController, :create_record
  end

  scope "/xrpc", PesqueWeb.Xrpc do
    pipe_through :write_limits

    post "/com.atproto.repo.putRecord", RepoController, :put_record
  end

  scope "/xrpc", PesqueWeb.Xrpc do
    pipe_through :write_limits

    post "/com.atproto.repo.deleteRecord", RepoController, :delete_record
  end

  scope "/xrpc", PesqueWeb.Xrpc do
    pipe_through :write_limits

    post "/com.atproto.repo.uploadBlob", RepoController, :upload_blob
  end

  scope "/xrpc", PesqueWeb.Xrpc do
    pipe_through :write_limits

    post "/com.atproto.repo.importRepo", RepoController, :import_repo
  end

  # OAuth. The metadata documents come first and are answered without a rate
  # limit for the same reason describeServer is: a client that cannot learn
  # where the authorization server is cannot get far enough to be worth
  # limiting.
  #
  # The rest get their own bucket rather than sharing :session. A sign-in is
  # several OAuth requests on top of the session request it replaces, so a
  # shared budget would let one login attempt spend the allowance the session
  # endpoints were given, and the two limits would stop meaning what their
  # numbers say.
  scope "/", PesqueWeb.OAuth do
    get "/.well-known/oauth-authorization-server", MetadataController, :authorization_server
    get "/.well-known/oauth-protected-resource", MetadataController, :protected_resource
    get "/oauth/jwks.json", MetadataController, :jwks
  end

  pipeline :oauth_limits do
    plug PesqueWeb.Plugs.RateLimit, bucket: :oauth, limit: 100, window: 3_600_000
  end

  scope "/oauth", PesqueWeb.OAuth do
    pipe_through :oauth_limits

    post "/par", AuthorizationController, :par
    get "/authorize", AuthorizationController, :authorize
    post "/authorize", AuthorizationController, :decide
    post "/token", TokenController, :token
    post "/revoke", TokenController, :revoke
  end

  # Preferences are local: the PDS owns the account's private document, and an
  # atproto-proxy header on either method is ignored. getPreferences unblocks
  # the official app at login.
  scope "/xrpc", PesqueWeb.Xrpc do
    pipe_through :read_limits

    get "/app.bsky.actor.getPreferences", PreferencesController, :get_preferences
  end

  scope "/xrpc", PesqueWeb.Xrpc do
    pipe_through :write_limits

    post "/app.bsky.actor.putPreferences", PreferencesController, :put_preferences
  end

  scope "/xrpc", PesqueWeb.Xrpc do
    pipe_through :read_limits

    get "/com.atproto.space.getSpace", SpaceController, :get_space
    get "/com.atproto.space.listSpaces", SpaceController, :list_spaces
    get "/com.atproto.space.getRecord", SpaceController, :get_record
    get "/com.atproto.space.listRecords", SpaceController, :list_records
    get "/com.atproto.space.getBlob", SpaceController, :get_blob
    get "/com.atproto.space.listBlobs", SpaceController, :list_blobs
    get "/com.atproto.space.getDelegationToken", SpaceController, :get_delegation_token
    get "/com.atproto.space.listWriters", SpaceController, :list_writers
    get "/com.atproto.space.getLatestCommit", SpaceController, :get_latest_commit
    get "/com.atproto.space.getRepo", SpaceController, :get_repo
    get "/com.atproto.space.exportSpaceMeta", SpaceController, :export_space_meta
    get "/com.atproto.space.listRepoOps", SpaceController, :list_repo_ops
    get "/com.atproto.memberspace.listMembers", SpaceController, :list_members
  end

  scope "/xrpc", PesqueWeb.Xrpc do
    pipe_through :write_limits

    post "/com.atproto.space.createSpace", SpaceController, :create_space
    post "/com.atproto.space.updateSpace", SpaceController, :update_space
    post "/com.atproto.space.deleteSpace", SpaceController, :delete_space
    post "/com.atproto.space.removeWriter", SpaceController, :remove_writer
    post "/com.atproto.space.createRecord", SpaceController, :create_record
    post "/com.atproto.space.putRecord", SpaceController, :put_record
    post "/com.atproto.space.deleteRecord", SpaceController, :delete_record
    post "/com.atproto.space.importRepo", SpaceController, :import_repo
    post "/com.atproto.space.importSpaceMeta", SpaceController, :import_space_meta
    post "/com.atproto.space.applyWrites", SpaceController, :apply_writes
    post "/com.atproto.space.clearRecords", SpaceController, :clear_records
    post "/com.atproto.space.authorizeSpaceSync", SpaceController, :authorize_space_sync
    post "/com.atproto.space.notifyRepoUpdate", SpaceController, :notify_repo_update
    post "/com.atproto.space.notifySpaceUpdate", SpaceController, :notify_space_update
    post "/com.atproto.space.confirmRegistration", SpaceController, :confirm_registration

    post "/com.atproto.space.notifyCredentialsRevoked",
         SpaceController,
         :notify_credentials_revoked

    post "/com.atproto.memberspace.putMembers", SpaceController, :put_members
    post "/com.atproto.memberspace.removeMembers", SpaceController, :remove_members
  end

  # Everything else: a method this server does not implement. An explicit
  # atproto-proxy target wins; without it, a configured default_appview forwards
  # only app.bsky.* methods. With no applicable target the answer remains 501.
  # This must stay last so local routes keep precedence.
  scope "/xrpc", PesqueWeb.Xrpc do
    pipe_through :proxy_limits

    match :*, "/*path", ProxyController, :forward
  end

  # The browser pages: a GET of the root, the signup form, and the page a
  # created account is redirected to. The host decides which page the root is;
  # the locale plug picks the language these pages and the consent page render
  # in. They read no body and write nothing, so they take the read budget like
  # any other public read.
  scope "/", PesqueWeb do
    pipe_through :read_limits

    get "/", PageController, :show
    get "/signup", SignupController, :show
    get "/signup/done", SignupController, :done
    get "/migrate", MigrateController, :show
    get "/migrate/:token", MigrateController, :status
  end

  # The one page a stranger can make the server work through, so it takes the
  # signup budget rather than the read budget it would otherwise share.
  scope "/", PesqueWeb do
    pipe_through :signup_limits

    post "/signup", SignupController, :create
  end

  # The form that starts a move and the one that answers its code: both are
  # POSTs a stranger can make the server work through, so they take the move
  # budget rather than the read budget the pages around them share.
  scope "/", PesqueWeb do
    pipe_through :migrate_limits

    post "/migrate", MigrateController, :create
    post "/migrate/:token/code", MigrateController, :submit_code
  end

  # The account pages are browser forms, so every answer is uncached and every
  # mutation is a POST. Sign-in and recovery are reachable without a session;
  # the rest require one and are split into reads and writes like the protocol
  # surface.
  scope "/account", PesqueWeb do
    pipe_through [:read_limits, :account_browser]

    get "/login", AccountAuthController, :login
    get "/forgot-password", AccountAuthController, :forgot_password
    get "/reset-password", AccountAuthController, :reset_password
  end

  scope "/account", PesqueWeb do
    pipe_through [:account_auth_limits, :account_browser]

    post "/login", AccountAuthController, :login
    post "/forgot-password", AccountAuthController, :request_password_reset
    post "/reset-password", AccountAuthController, :reset_password_with_token
  end

  scope "/account", PesqueWeb do
    pipe_through [:read_limits, :account_required]

    get "/", AccountController, :show
    get "/security", AccountSecurityController, :show
    get "/apps", AccountAppsController, :show
    get "/export", AccountController, :export
  end

  scope "/account", PesqueWeb do
    pipe_through [:write_limits, :account_required]

    post "/logout", AccountAuthController, :logout
    post "/handle", AccountController, :handle
    post "/deactivate", AccountController, :deactivate
    post "/activate", AccountController, :activate
    post "/delete/request", AccountController, :request_delete
    post "/delete", AccountController, :delete
    post "/email/confirm/request", AccountSecurityController, :request_email_confirmation
    post "/email/confirm", AccountSecurityController, :confirm_email
    post "/email/update/request", AccountSecurityController, :request_email_update
    post "/email/update", AccountSecurityController, :update_email
    post "/email/2fa", AccountSecurityController, :update_email_factor
    post "/password", AccountSecurityController, :update_password
    post "/oauth/revoke", AccountAppsController, :revoke_oauth
    post "/oauth/revoke-all", AccountAppsController, :revoke_all_oauth
    post "/app-passwords", AccountAppsController, :create_app_password
    post "/app-passwords/revoke", AccountAppsController, :revoke_app_password
  end
end
