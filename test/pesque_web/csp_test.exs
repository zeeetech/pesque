defmodule PesqueWeb.CspTest do
  @moduledoc """
  The form policy is widened with a redirect target chosen by a client. A
  redirect URI that carries another directive, a dangerous scheme or a
  character that can break the header must leave the policy at `form/0`.
  """

  use ExUnit.Case, async: true

  alias PesqueWeb.Csp

  describe "form/1" do
    test "refuses dangerous redirect_uri schemes" do
      base = Csp.form()

      for redirect_uri <- [
            "javascript:alert(1)",
            "data:text/html,foo",
            "vbscript:foo",
            "file:///etc/passwd",
            "blob:https://example.com/1"
          ] do
        assert Csp.form(redirect_uri) == base,
               "accepted unsafe redirect_uri #{inspect(redirect_uri)}"
      end
    end

    test "refuses redirect_uris that can inject another directive" do
      base = Csp.form()

      for redirect_uri <- [
            "https://evil.com; script-src 'unsafe-inline'",
            "https://evil.com/cb\r\nX-Injected: 1",
            "com.app;script-src *:/cb",
            "https://evil.com/cb with space",
            "https://evil.com/cb'quoted'",
            "https://evil.com/cb\"quoted\""
          ] do
        assert Csp.form(redirect_uri) == base,
               "accepted unsafe redirect_uri #{inspect(redirect_uri)}"
      end
    end

    test "adds an HTTPS origin to form-action" do
      assert Csp.form("https://app.example/cb") =~
               "form-action 'self' https://app.example"
    end

    test "adds a loopback IPv4 origin, including its port, to form-action" do
      assert Csp.form("http://127.0.0.1:8080/cb") ==
               Csp.form() <> " http://127.0.0.1:8080"
    end

    test "adds a bracketed loopback IPv6 origin, including its port, to form-action" do
      assert Csp.form("http://[::1]:8080/cb") ==
               Csp.form() <> " http://[::1]:8080"
    end

    test "adds a native app's private-use scheme to form-action" do
      assert Csp.form("com.example.app:/callback") ==
               Csp.form() <> " com.example.app:"
    end
  end
end
