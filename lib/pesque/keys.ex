defmodule Pesque.Keys do
  @moduledoc """
  Private signing key files, one per DID.

  The file name is a digest of the DID rather than the DID itself, for the
  reasons given on Storage.digest_name/1.
  """

  alias Pesque.Crypto.P256
  alias Pesque.Secp256k1
  alias Pesque.Storage

  @doc "Path of the key file for a DID."
  def path(did) do
    Path.join(Storage.keys_dir(), Storage.digest_name(did) <> ".key")
  end

  @doc "Path of the KEM key file for a DID."
  def kem_path(did) do
    Path.join(Storage.keys_dir(), Storage.digest_name(did) <> ".kem.key")
  end

  @doc """
  Generates a key for a DID and claims its file exclusively.

  Exclusive is the point: two createAccount calls for one handle race here,
  and the loser gets {:error, :eexist} instead of overwriting the winner's
  key with a fresh one the winner has already published.

  The chmod is not a leftover. It cannot be replaced by a mode on the open,
  because Erlang's file:open/2 has no creation-mode option: `{:mode, 0o600}`
  is accepted and ignored, and the file lands 0644 under the umask. A
  descriptor opened in the window between the create and the chmod therefore
  does keep reading the key, and closing that window needs a mode that
  open(2) honours, which this API does not offer. What the ordering buys is
  that the window holds an empty file rather than a private key, and
  keys_dir is 0700 (Storage.init!/1), so a local process that is not this
  user cannot reach the path at all.
  """
  def create_exclusive(did) do
    {pub, priv} = Secp256k1.generate_keypair()

    case write(path(did), priv) do
      {:ok, _path} ->
        {:ok, %{priv: priv, pub: pub, pub_multibase: Secp256k1.public_key_multibase(pub)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Generates a P-256 KEM key for a DID and claims its file exclusively."
  def create_kem_exclusive(did) do
    {pub, priv} = P256.generate_keypair()
    create_kem_exclusive(did, pub, priv)
  end

  @doc "Writes a pre-generated P-256 KEM keypair, claiming its file exclusively."
  def create_kem_exclusive(did, pub, priv) do
    case write(kem_path(did), priv) do
      {:ok, _path} ->
        {:ok, kem_keypair(priv, pub)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Reads the private key for a DID."
  def load(did), do: File.read(path(did))

  @doc "Reads the P-256 KEM private key for a DID."
  def load_kem(did), do: File.read(kem_path(did))

  @doc """
  Reads the key for a DID, generating one when the file is absent.

  A repo whose DID was never provisioned through create_account/4 would
  otherwise have no key to sign with, and refusing to start is worse than
  minting one: an unpublished key still yields a repo nobody can verify.

  A key that exists but cannot be read answers {:error, {:key_unreadable, path, reason}}
  rather than raising, so a caller decides whether that is a boot failure or
  something to log and keep going.
  """
  def ensure(did) do
    case load(did) do
      {:ok, priv} ->
        {:ok, keypair(priv)}

      {:error, :enoent} ->
        create_exclusive(did)

      {:error, reason} ->
        {:error, {:key_unreadable, path(did), reason}}
    end
  end

  @doc """
  Reads the P-256 KEM key for a DID, generating one when the file is absent.

  A creator that loses the race gets {:error, :eexist}; the file is then
  already there, so this retries the read once. A key that exists but cannot
  be read answers {:error, {:key_unreadable, path, reason}} like ensure/1.
  """
  def ensure_kem(did) do
    case load_kem(did) do
      {:ok, priv} ->
        {:ok, kem_keypair(priv)}

      {:error, :enoent} ->
        case create_kem_exclusive(did) do
          {:error, :eexist} ->
            case load_kem(did) do
              {:ok, priv} ->
                {:ok, kem_keypair(priv)}

              {:error, reason} ->
                {:error, {:key_unreadable, kem_path(did), reason}}
            end

          {:ok, _keypair} = ok ->
            ok

          {:error, reason} ->
            {:error, reason}
        end

      {:error, reason} ->
        {:error, {:key_unreadable, kem_path(did), reason}}
    end
  end

  @doc "Removes the key file for a DID."
  def delete(did), do: File.rm(path(did))

  @doc "Removes the P-256 KEM key file for a DID."
  def delete_kem(did), do: File.rm(kem_path(did))

  @doc "`publicKeyMultibase` for a private key."
  def public_key_multibase(priv) do
    Secp256k1.public_key_multibase(Secp256k1.public_from_private(priv))
  end

  @doc "`publicKeyMultibase` for a P-256 KEM private key."
  def kem_public_key_multibase(priv) do
    priv |> P256.public_from_private() |> P256.public_key_multibase()
  end

  defp write(path, priv), do: Storage.write_private(path, priv)

  defp keypair(priv) do
    pub = Secp256k1.public_from_private(priv)
    %{priv: priv, pub: pub, pub_multibase: Secp256k1.public_key_multibase(pub)}
  end

  defp kem_keypair(priv) do
    kem_keypair(priv, P256.public_from_private(priv))
  end

  defp kem_keypair(priv, pub) do
    %{
      priv: priv,
      pub: pub,
      pub_multibase: P256.public_key_multibase(pub),
      did_key: P256.did_key(pub)
    }
  end
end
