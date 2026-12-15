defmodule EmailProvider.RetentionTest do
  @moduledoc """
  What retention drops, and the three things it must never touch.
  """

  use EmailProvider.DataCase, async: false

  alias EmailProvider.Mail.Message
  alias EmailProvider.Repo
  alias EmailProvider.Retention

  import EmailProvider.Fixtures

  @mime String.duplicate("x", 4_000)
  @html String.duplicate("y", 1_000)

  setup do
    user = user_fixture()
    %{domain: domain_fixture(user), user: user}
  end

  defp insert_message(context, attrs) do
    days = Keyword.get(attrs, :days_old, 90)
    when_sent = DateTime.utc_now() |> DateTime.add(-days * 86_400, :second)

    %Message{
      domain_id: context.domain.id,
      user_id: context.user.id,
      storage_key: "k#{System.unique_integer([:positive])}",
      rfc_message_id: "<#{System.unique_integer([:positive])}@example.test>",
      direction: Keyword.get(attrs, :direction, "outbound"),
      status: Keyword.get(attrs, :status, "sent"),
      sender: "logan@example.test",
      recipients: ["reader@example.test"],
      subject: "The morning brief",
      body_text: "the plain text that survives",
      body_html: Keyword.get(attrs, :html, @html),
      mime_raw: Keyword.get(attrs, :mime, @mime),
      tags: ["ceo-2026-09-01"],
      inserted_at: when_sent,
      updated_at: when_sent
    }
    |> Repo.insert!()
  end

  defp reload(message), do: Repo.get!(Message, message.id)

  describe "what it drops" do
    test "the bodies of old sent mail", ctx do
      message = insert_message(ctx, [])

      summary = Retention.prune(days: 30)

      assert summary.messages == 1
      assert summary.bytes == byte_size(@mime) + byte_size(@html)

      kept = reload(message)
      assert kept.mime_raw == nil
      assert kept.body_html == nil
    end

    test "but keeps everything the reports actually read", ctx do
      message = insert_message(ctx, [])
      Retention.prune(days: 30)
      kept = reload(message)

      assert kept.body_text == "the plain text that survives"
      assert kept.recipients == ["reader@example.test"]
      assert kept.subject == "The morning brief"
      assert kept.status == "sent"
      assert kept.tags == ["ceo-2026-09-01"]
    end

    test "failed and rejected mail too - it is just as dead", ctx do
      for status <- ~w(failed rejected) do
        message = insert_message(ctx, status: status)
        Retention.prune(days: 30)
        assert reload(message).mime_raw == nil, status
      end
    end
  end

  describe "what it must never touch" do
    test "inbound mail, which is somebody's mailbox and not a log", ctx do
      message = insert_message(ctx, direction: "inbound", status: "received")

      assert Retention.prune(days: 30).messages == 0
      assert reload(message).mime_raw == @mime
    end

    test "mail that has not been sent yet and still needs its bytes", ctx do
      for status <- ~w(queued scheduled) do
        message = insert_message(ctx, status: status)
        assert Retention.prune(days: 30).messages == 0, status
        assert reload(message).mime_raw == @mime, status
      end
    end

    test "anything inside the window", ctx do
      message = insert_message(ctx, days_old: 5)

      assert Retention.prune(days: 30).messages == 0
      assert reload(message).mime_raw == @mime
    end
  end

  describe "running it" do
    test "a dry run reports the same figures and changes nothing", ctx do
      message = insert_message(ctx, [])

      dry = Retention.dry_run(days: 30)

      assert dry.dry_run
      assert dry.messages == 1
      assert dry.bytes == byte_size(@mime) + byte_size(@html)
      assert reload(message).mime_raw == @mime

      assert Retention.prune(days: 30).messages == 1
    end

    test "a second run finds nothing left to do", ctx do
      insert_message(ctx, [])

      assert Retention.prune(days: 30).messages == 1
      assert Retention.prune(days: 30).messages == 0
    end

    test "more rows than fit one batch are all dealt with", ctx do
      for _ <- 1..5, do: insert_message(ctx, [])

      summary = Retention.prune(days: 30, batch: 2)

      assert summary.messages == 5
      assert summary.batches == 3
      assert Repo.aggregate(Message, :count) == 5
    end

    test "a row whose bodies are already gone is not counted again", ctx do
      insert_message(ctx, mime: nil, html: nil)
      assert Retention.prune(days: 30).messages == 0
    end
  end

  describe "configuration" do
    test "the window and the switch come from config" do
      assert Retention.days() == 30
      assert Retention.enabled?()
    end

    test "the cutoff reported is the one that was used" do
      summary = Retention.dry_run(days: 7)
      assert summary.days == 7
      expected = NaiveDateTime.utc_now() |> NaiveDateTime.add(-7 * 86_400, :second)
      assert abs(NaiveDateTime.diff(summary.cutoff, expected)) < 60
    end
  end
end
