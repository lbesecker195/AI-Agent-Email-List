defmodule EmailProvider.AdminTest do
  use EmailProvider.DataCase, async: false

  import EmailProvider.Fixtures

  alias EmailProvider.{Admin, Mail, Repo}
  alias EmailProvider.Domains.Domain
  alias EmailProvider.Mail.Message

  defp receive_one(domain) do
    {:ok, _} =
      Mail.receive_message(domain, %{
        sender: "someone@partner.test",
        recipients: ["inbox@#{domain.name}"],
        subject: "Inbound",
        text: "hello"
      })
  end

  # The queue is what sets `delivered_at` in production; these tests are about
  # the arithmetic over it, so they mark the message delivered directly rather
  # than driving a delivery.
  defp deliver(message) do
    message
    |> Message.changeset(%{status: "sent", delivered_at: DateTime.utc_now()})
    |> Repo.update!()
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

    test "rates opens and clicks against delivered mail" do
      user = user_fixture()
      domain = domain_fixture(user)

      [one, two | _] =
        for _ <- 1..4 do
          {:ok, [message]} = Mail.send_message(user, domain, send_params(domain))
          deliver(message)
        end

      # Opened twice, counted once: a rate is the share of mail that was
      # opened, and repeat opens would push it past 100%.
      Mail.record_event(one, "opened")
      Mail.record_event(one, "opened")
      Mail.record_event(two, "opened")
      Mail.record_event(two, "clicked")

      assert %{delivered: 4, opened: 2, clicked: 1, open_rate: 50.0, click_rate: 25.0} =
               row(domain.name)
    end

    test "has no rate to report for a domain with nothing delivered" do
      user = user_fixture()
      domain = domain_fixture(user)

      {:ok, _} = Mail.send_message(user, domain, send_params(domain))

      assert %{sent: 1, delivered: 0, open_rate: nil, click_rate: nil} = row(domain.name)
    end

    test "counts no open against mail that never left" do
      user = user_fixture()
      domain = domain_fixture(user)

      {:ok, [sent]} = Mail.send_message(user, domain, send_params(domain))
      deliver(sent)

      {:ok, [tested]} =
        Mail.send_message(user, domain, send_params(domain, %{"o:testmode" => "yes"}))

      Mail.record_event(sent, "opened")
      Mail.record_event(tested, "opened")

      # The test-mode open is not in the denominator, so it must not be in the
      # numerator either — otherwise the rate reads 200%.
      assert %{delivered: 1, opened: 1, open_rate: 100.0} = row(domain.name)
    end
  end
end
