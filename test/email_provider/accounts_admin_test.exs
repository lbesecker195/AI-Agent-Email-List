defmodule EmailProvider.AccountsAdminTest do
  use EmailProvider.DataCase, async: true

  import EmailProvider.Fixtures
  import ExUnit.CaptureIO

  alias EmailProvider.{Accounts, Release}

  test "nobody is an admin by default" do
    refute Accounts.admin?(user_fixture())
  end

  test "signing up cannot make an account admin, however the flag is spelled" do
    # Atom keys from code, string keys as a form or the JSON API sends them.
    attempts = [
      %{email: unique_email(), password: "correct horse battery", admin: true},
      %{"email" => unique_email(), "password" => "correct horse battery", "admin" => "true"}
    ]

    for attrs <- attempts do
      {:ok, user} = Accounts.register_user(attrs)

      refute user.admin
      refute Accounts.admin?(Accounts.get_user(user.id))
    end
  end

  test "granted and revoked deliberately" do
    user = user_fixture()

    {:ok, user} = Accounts.set_admin(user, true)
    assert Accounts.admin?(user)

    {:ok, user} = Accounts.set_admin(user, false)
    refute Accounts.admin?(user)
  end

  test "a suspended admin is not an admin" do
    {:ok, user} = Accounts.set_admin(user_fixture(), true)

    {:ok, user} =
      user |> EmailProvider.Accounts.User.changeset(%{status: "suspended"}) |> Repo.update()

    refute Accounts.admin?(user)
  end

  test "granted by email, ignoring case, and refused for an address nobody has" do
    user = user_fixture()

    assert {:ok, %{admin: true}} = Accounts.set_admin_by_email(String.upcase(user.email), true)
    assert {:error, :not_found} = Accounts.set_admin_by_email("nobody@nowhere.test", true)
  end

  test "the release command grants and revokes, and says what it did" do
    user = user_fixture()

    assert capture_io(fn -> assert {:ok, _} = Release.grant_admin(user.email) end) =~ "granted"
    assert Accounts.admin?(Accounts.get_user(user.id))

    assert capture_io(fn -> assert {:ok, _} = Release.revoke_admin(user.email) end) =~ "revoked"
    refute Accounts.admin?(Accounts.get_user(user.id))

    assert capture_io(:stderr, fn ->
             assert {:error, :not_found} = Release.grant_admin("nobody@nowhere.test")
           end) =~ "Sign up first"
  end
end
