defmodule Pesque.Accounts do
  @moduledoc "Account lifecycle and session issuance."

  alias Pesque.Accounts.Invites
  alias Pesque.Accounts.Sessions
  alias Pesque.Accounts.Users
  alias Pesque.Accounts.WebSessions

  @doc "Whether any account exists yet. Drives the first-boot hint."
  defdelegate empty?(), to: Users

  @doc """
  Creates a local account from a handle, an email, and a password.

  The handle is the whole identifier: the username is derived from it, and
  under multi the domain must equal the handle domain exactly, so a
  lookalike domain is rejected rather than normalized into acceptance.
  :invite_code, when given, is claimed in the same transaction that inserts
  the account, so a code spent on an insert that failed is spendable again.

  The order below is load-bearing. RepoServer.init/1 loads the key for the
  DID it is given, so the key file has to be claimed and the user row committed
  before the repo starts. insert/7 emits #account after the transaction; this
  path then starts the repo and verifies its genesis metadata before returning.
  A pending genesis retry is reported as an error. A failed insert removes the
  key file again, since an orphan there makes the next attempt at the same
  handle fail on the exclusive create. The hash is computed outside the
  transaction because argon2 would hold SQLite's single write lock for the
  whole hash, and a wrong invite code is answered before any hash is burned.
  """
  defdelegate create_account(arg1, arg2, arg3, arg4 \\ []), to: Users

  @doc """
  Creates the local account an imported DID lands on, deactivated and empty.

  The DID is the caller's, not one derived from the handle: an import moves an
  identity this server did not mint, and control of it is proven at the
  endpoint with a service-auth token signed by the DID's key. A handle under
  this server's own domain is resolved locally; any other handle has to
  resolve to the imported DID in both directions before a row is written.

  The account starts deactivated, so nothing is served or written until
  activateAccount; the repo is empty until importRepo fills it. The same key
  claim and password hash as create_account/4, and the same invite-code rules.
  """
  defdelegate create_imported_account(arg1, arg2, arg3, arg4, arg5 \\ []), to: Users

  @doc """
  Creates `code_count` invite codes, each good for `use_count` accounts, and
  answers them grouped by the account they were made for.

  A server whose registration is closed has no public way in, so this is how
  an operator hands accounts out. `for_accounts` restricts the codes to those
  DIDs and answers one group per DID; a code made for nobody is spendable by
  any account. Both counts are bounded here because an authenticated caller
  is not the same thing as the operator.
  """
  defdelegate create_invite_codes(arg1, arg2, arg3 \\ []), to: Invites

  @doc "The account with a DID, or nil."
  defdelegate get_user(arg1), to: Users

  @doc """
  Whether an account's repo is served here.

  False for a DID this server does not host: there is no account whose state
  could be active. A repo that has never been written to is active; the
  callers answer the empty-repo case separately.
  """
  defdelegate repo_active?(arg1), to: Users

  @doc """
  The DIDs of every hosted account that is deactivated, as a set.

  One query rather than one per DID: listRepos enumerates the whole server, so
  asking the users table per row would turn a single answer into a thousand.
  """
  defdelegate deactivated_dids(), to: Users

  @doc """
  The DIDs of every hosted account, ordered, for a whole-server listing.

  Only the DID is selected: this enumerates accounts to anyone who asks, so it
  must not be able to hand back a row carrying an email or a password hash.
  """
  defdelegate hosted_dids(arg1, arg2), to: Users

  @doc "Every hosted DID, ordered. The whole set, for a maintenance sweep."
  defdelegate hosted_dids(), to: Users

  @doc """
  The DID document of the account named by a username, or of the account itself.

  The struct clause exists because the single account under single
  has no username, so its document is not reachable by one.
  """
  defdelegate did_document_for(arg1), to: Users

  @doc """
  The canonical DID of the local account named by an identifier, or {:error, reason}.

  A DID is looked up by the string it is stored under, not re-derived from
  the host and port the server currently runs on: did:web percent-encodes a
  non-default port, so re-deriving it turns moving from port 4000 to 443
  into a total lockout. Handles still go through the derivation, since a
  handle has to become a DID before it can be looked up.
  """
  defdelegate repo_did(arg1), to: Users

  @doc """
  Whether the authenticated account owns the repo an identifier names.

  Both sides are canonical DIDs by the time they are compared, and an unknown
  repo and another account's repo answer identically, so the write path
  cannot be used to ask which DIDs this server hosts.

  A deactivated account owns nothing writable. The check lives here rather
  than in the RepoServer because this is the one gate every write already
  passes through, so the deactivation rule is not a second rule kept
  somewhere else.
  """
  defdelegate authorize_write(arg1, arg2), to: Users

  @doc """
  Deactivates an account and announces it.

  The repo's rows, blocks and key stay: activateAccount puts it back without
  anything having to be rebuilt. What stops is the write path, through
  authorize_write/2. deleteAfter is a recommendation about how long to hold
  the deactivated account, not an instruction: nothing here deletes anything
  on a schedule, and delete_account/4 remains the only destructive path.

  The frame goes out after the row is updated, so a mirror that hears the
  deactivation and immediately asks getRepoStatus already reads it as inactive.
  """
  defdelegate deactivate_account(arg1), to: Users

  @doc """
  Reactivates a deactivated account and announces it.

  Reverses deactivate_account/1. The repo was never torn down, so this is the
  row moving back and nothing else. The announcement is the `#account` frame
  followed by a `#sync` of the stored head, so activation does not create a new
  commit or move the repo's rev.
  """
  defdelegate activate_account(arg1), to: Users

  @doc """
  Announces an already-active account without changing it: the `#account` frame
  followed by a `#sync` of its current head.

  Used at the end of a migration, after the account is active here and the old
  PDS deactivated, so this PDS's activation is the last account event for the
  DID on the wire: a consumer that applies the deactivation the old PDS still
  emits would otherwise end with the account marked deactivated.
  """
  defdelegate announce_active(arg1), to: Users

  @doc """
  Replaces an account's password and ends every session it holds.

  The direct, operator-driven reset, for a caller that already holds the
  account. The spec's own reset goes through `reset_password_with_token/2`,
  which spends a code from requestPasswordReset first; both end in this write.

  The hash and the teardown are one operation from the operator's point of
  view: a reset that left the attacker's sessions live would not be a reset.
  The row update, the refresh tokens and the OAuth tokens are one
  transaction, so a crash between them cannot leave live sessions under a
  new password. The password goes through the same checks and the same hash
  as create_account/4, computed outside the transaction for the same reason
  it is there: argon2 must not hold SQLite's single write lock.
  """
  defdelegate reset_password(arg1, arg2), to: Users

  @doc """
  Resets an account's password using a code from requestPasswordReset.

  The code names the account, so no did or session is needed: the only proof
  is the token requestPasswordReset issued, and that is never answered to the
  anonymous caller. The spend and the write are one transaction, so a reset
  that fails does not leave the code consumed.

  Answers :ok or `{:error, reason}`; an unknown, spent or expired code is
  `:invalid_token` or `:expired_token`.
  """
  defdelegate reset_password_with_token(arg1, arg2), to: Users

  @doc """
  Issues the single-use code `confirm_email/3` spends.

  Configured delivery emails this code to the account holder or leaves it for
  the operator. It is also mintable through
  `pesque account token --purpose email`.

  The token is stored hashed, expires in 15 minutes, and is single use. Answers
  `{:ok, %{token:, expires_at:}}` or `{:error, reason}`.
  """
  defdelegate request_email_confirmation(arg1), to: Users

  @doc """
  Confirms an account's email with a code from requestEmailConfirmation.

  The code is bound to the address it was minted for, so an email that is not
  this account's is refused before the code is touched: a caller cannot confirm
  an address the code does not name. The spend and the timestamp are one
  transaction, so a confirm that fails does not leave the code consumed.

  Answers :ok or `{:error, reason}`.
  """
  defdelegate confirm_email(arg1, arg2, arg3), to: Users

  @doc """
  The `tokenRequired` answer updateEmail reads, and the code it then needs.

  A confirmed address is the thing a stolen session must not be able to move,
  so moving it takes a code minted to that address: this issues one and answers
  `tokenRequired: true`. An account whose address was never confirmed has
  nothing to protect, so it answers `tokenRequired: false` and mints nothing;
  `updateEmail` then needs no token.

  Answers `{:ok, %{token_required: boolean}}`, carrying `:token` and
  `:expires_at` when one was issued, or `{:error, reason}`.
  """
  defdelegate request_email_update(arg1), to: Users

  @doc """
  Updates an account's email, spending a code first when the current address is
  confirmed.

  A new address is unconfirmed by definition: it is only proven once a code
  minted to it is spent through confirmEmail, so the timestamp is cleared here
  rather than carried over. The spend and the write are one transaction, so a
  change that fails does not leave the code consumed, and the address cannot
  move without it.

  The new address must not collide with another account's email or handle, the
  same cross-namespace rule createAccount enforces. Answers `{:ok, user}` or
  `{:error, reason}`.
  """
  defdelegate update_email(arg1, arg2, arg3, arg4 \\ nil), to: Users

  @doc """
  Issues the single-use code `reset_password_with_token/2` spends.

  The requester is anonymous, so a miss is answered with :ok rather than an
  error: telling a stranger whether an address has an account here would be the
  enumeration the silent request exists to avoid. On a hit configured delivery
  carries the code, mintable through `pesque account token --purpose password-reset`; it is
  never answered in the body, because that body goes to the requester.

  A `%User{}` issues for that account directly, which is how the CLI verb mints
  one. Answers `:ok`, `{:ok, %{token:, expires_at:}}` or `{:error, reason}`.
  """
  defdelegate request_password_reset(arg1), to: Users

  @doc "The DID of the account owning a handle, or {:error, reason}. Consults the users table."
  defdelegate resolve_handle(arg1), to: Users

  @doc """
  Whether a handle is free to register here.

  True when the handle's label and domain are valid for this server and no
  account already holds it, as a handle or as an email. The same gates
  create_account/4 applies, so a client that asks before it commits gets the
  answer the commit would give.
  """
  defdelegate handle_available?(arg1), to: Users

  @doc """
  Available handles to offer when `handle` is taken, shaped for
  com.atproto.temp.checkHandleAvailability.

  Candidates are the handle with a numeric or random suffix, plus one built
  from the email's local part when one is given, and only the ones this server
  would actually accept are returned. A handle on a foreign domain has no local
  candidates to vary, so it answers none.
  """
  defdelegate handle_suggestions(arg1, arg2 \\ nil), to: Users

  @doc """
  The invite codes earmarked for an account, oldest first.

  pesque's codes are minted by the operator, not by accounts, so "the account's
  codes" are the ones whose `for_accounts` names it: a code created for nobody
  belongs to no account and is not returned. `:include_used` (default true)
  drops codes with no uses left when false.
  """
  defdelegate invite_codes_for(arg1, arg2 \\ []), to: Invites

  @doc """
  The invite codes on this server, oldest first.

  `:include_used` (default false) includes codes with no uses left when true.
  """
  defdelegate list_invite_codes(opts \\ []), to: Invites

  @doc """
  Deletes an invite code, so it can no longer be spent.

  Answers :ok or `{:error, :not_found}`; an empty code is
  `{:error, :invite_code_required}`.
  """
  defdelegate revoke_invite_code(code), to: Invites

  @doc """
  Moves an account to a new handle and announces it.

  The new handle goes through the same two gates create_account/4 applies: the
  mode's own syntax and domain rules, and the users table for availability. The
  account's own row is excluded from the availability check, so setting the
  handle an account already has is a no-op rather than a collision with itself.
  A did:plc account may move to a handle on a foreign domain; a did:web
  account keeps a handle under this server's domain, because its document is
  served here.

  Only the handle moves. The DID was minted once, when the account was created,
  and every record, block and meta row is keyed by it, so a handle change that
  re-derived the DID would strand all of them.
  """
  defdelegate update_handle(arg1, arg2), to: Users

  @doc "Verifies a handle/email + password pair. Constant-ish time by construction."
  defdelegate verify_login(arg1, arg2), to: Sessions

  @doc """
  Verifies a handle/email + password pair where the password may also be one of
  the account's app passwords.

  Answers {:ok, user, app_password} or :error; a nil app password means the
  account password matched, and a non-nil one is the credential the session
  must be narrowed by. This is the createSession check and nothing else's: the
  OAuth authorize page deliberately keeps verify_login/2, because an app
  password approving an OAuth request is the app-password reduction undone.
  """
  defdelegate verify_session_credentials(arg1, arg2, arg3 \\ nil), to: Sessions

  @doc """
  Creates a browser session for an account.

  Answers `{:ok, %{token:, csrf_token:, expires_at:}}`; only the session token
  is stored hashed.
  """
  defdelegate create_web_session(arg1), to: WebSessions

  @doc "The live browser session a raw token names, or `{:error, :invalid_session}`."
  defdelegate fetch_web_session(arg1), to: WebSessions

  @doc "Deletes the browser session a raw token names. Idempotent."
  defdelegate delete_web_session(arg1), to: WebSessions

  @doc "Deletes every browser session for an account. Idempotent."
  defdelegate delete_all_web_sessions(arg1), to: WebSessions

  @doc """
  Verifies the email factor of a password-proven browser login.

  Answers `{:ok, user, nil}` or `{:error, :auth_factor_required}`.
  """
  defdelegate verify_email_factor(arg1, arg2), to: Sessions

  @doc """
  Creates a named app password. The password is answered once, in this result,
  and is unrecoverable afterwards: only its hash is stored.

  `privileged` decides the tier of every session opened with it (see
  issue_session/2). A name the account already uses is refused, so a client
  cannot silently replace a credential by re-using its name; after a revoke,
  the name is free again.
  """
  defdelegate create_app_password(arg1, arg2, arg3), to: Sessions

  @doc "Every app password for an account, newest first. The hashes stay in the rows; only this server reads them."
  defdelegate list_app_passwords(arg1), to: Sessions

  @doc """
  Revokes an app password by name, and every session opened with it, in one
  transaction: a revoked credential whose refresh tokens lived on would be a
  revocation that changed nothing for a logged-in client.

  Idempotent: a name no row answers is the state the caller asked for, so it is
  still :ok. OAuth tokens are not touched, because an app password never opens
  an OAuth session.
  """
  defdelegate revoke_app_password(arg1, arg2), to: Sessions

  @doc """
  Issues an access/refresh pair and registers the refresh jti as live.

  The session is narrowed to the app password it was opened with: the access
  token carries the tier as its scope claim (the same claim the plug reads
  for OAuth tokens), and the refresh row names the credential, so rotating
  re-reads the credential's privilege and revoking it kills the session.
  """
  defdelegate issue_session(arg1, arg2 \\ []), to: Sessions

  @doc """
  Rotates a live refresh token into a new pair. Reuse of a dead token fails.

  The account comes back with the pair because the caller has to answer as
  that account: the refresh token's subject is the only thing that says which
  one, and a subject naming no account is a dead token.

  The row's own did is compared to the subject rather than assumed. The two
  cannot disagree today, since this server signed the token and the jti is
  unique, but a mismatch here is the one thing that would hand one account's
  session to another, and the column is written and indexed, so reading it
  keeps the index from migration 010 worth anything.
  """
  defdelegate rotate_session(arg1), to: Sessions

  @doc """
  The facts a deletion destroys, read and never written.

  Both delete paths print from this one read - the dry run's whole answer and
  the real run's before-picture - so the rehearsal cannot promise something
  the action would not do. The event count is how much of the firehose log
  speaks for the DID; those rows survive the deletion (delete_repo_data!/1
  keeps the log), and the summary says so.
  """
  defdelegate describe_deletion(arg1), to: Users

  @doc """
  Issues a short-lived, single-use token authorizing this account's deletion.

  The lexicon says the token reaches the account holder by email. There is no
  mail here and no outbound HTTP, so the token is answered in the response body
  instead: a server that recorded a token it never delivered would leave the
  account undeletable, and the caller is already the authenticated owner.

  Only the hash is stored, so this table is not a set of live delete buttons.
  """
  defdelegate request_account_delete(arg1), to: Users

  @doc """
  Deletes an account and everything it owns.

  Three things have to agree before anything is destroyed: the `did` names the
  authenticated account, the password is the account's, and the deletion token
  is this account's, unexpired and unused. The token is spent by a conditional
  update inside the deletion transaction, so two callers racing with one token
  produce one deletion and one :invalid_token.

  The order below is load-bearing. The repo process is stopped first, because a
  RepoServer holds the entry map and tid counter the rows are about to lose, and
  a write landing after the deletes would resurrect them. The `#account` frame
  goes out before the row disappears, so a mirror learns the account went away
  rather than only noticing it stopped. The rows go in one transaction, so a
  failure partway through leaves the account whole rather than a repo with no
  owner. The files go last, after the rows, so a crash between them leaves an
  orphan file no reader can reach rather than a row pointing at bytes that are
  gone. Event rows are kept: the firehose log is the record the account was
  deleted, and pruning it would punch a hole in the sequence a consumer
  replaying from before the hole would never hear about.
  """
  defdelegate delete_account(arg1, arg2, arg3, arg4), to: Users

  @doc "Revokes the presented refresh token (logout)."
  defdelegate revoke_session(arg1), to: Sessions
end
