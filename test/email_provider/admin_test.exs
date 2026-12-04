defmodule EmailProvider.AdminTest do
  use EmailProvider.DataCase, async: false

  import EmailProvider.Fixtures

  alias EmailProvider.{Admin, Mail, Repo}
  alias EmailProvider.Domains.Domain

  defp receive_one(domain) do
    {:ok, _} =
      Mail.receive_message(domain, %{
        sender: "someone@partner.test",
        recipients: ["inbox@#{domain.name}"],
        subject: "Inbound",
        text: "hello"
      })
  end

  defp backdate(domain, days) do
    added = DateTime.add(DateTime.utc_now(), -days * 86_400, :second)
    Repo.update_all(from(d in Domain, where: d.id == ^domain.id), set: [inserted_at: added])
    domain
  end

  defp row(name), do: Enum.find(Admin.domain_activity(), &(&1.name == name))

  describe "domain_activity/1" do
    test "lists every domain, including ones that have never carried mail" do
      user = user_fixture()
      busy = domain_fixture(user)
      idle = domain_fixture(user, %{verified: false})

      {:ok, _} = Mail.send_message(user, busy, send_params(busy))

      assert %{sent: 1, received: 0, owner: owner} = row(busy.name)
      assert owner == user.email

      assert %{sent: 0, received: 0, state: "unverified", last_message_at: nil} = row(idle.name)
    end

    test "counts sent and received separately, and leaves test mode out of sent" do
      user = user_fixture()
      domain = domain_fixture(user)

      {:ok, _} = Mail.send_message(user, domain, send_params(domain))
      {:ok, _} = Mail.send_message(user, domain, send_params(domain, %{"o:testmode" => "yes"}))
      receive_one(domain)
      receive_one(domain)

      assert %{sent: 1, received: 2, test_mode: 1, last_message_at: %DateTime{}} =
               row(domain.name)
    end

    test "averages over every day since the domain was added, that day included" do
      user = user_fixture()
      domain = domain_fixture(user)

      for _ <- 1..5, do: {:ok, _} = Mail.send_message(user, domain, send_params(domain))
      for _ <- 1..3, do: receive_one(domain)

      backdate(domain, 9)

      assert %{days: 10, sent_per_day: 0.5, received_per_day: 0.3} = row(domain.name)
    end

    test "a domain added today divides by one, not zero" do
      user = user_fixture()
      domain = domain_fixture(user)
      receive_one(domain)

      assert %{days: 1, sent_per_day: +0.0, received_per_day: 1.0} = row(domain.name)
    end
  end
end
