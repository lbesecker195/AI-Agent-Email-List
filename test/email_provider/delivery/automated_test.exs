defmodule EmailProvider.Delivery.AutomatedTest do
  use ExUnit.Case, async: true

  alias EmailProvider.Delivery.Automated

  @chrome "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/155.0.0.0 Safari/537.36"

  describe "a person" do
    test "a current browser, opening at a human pace" do
      assert Automated.classify(@chrome, 300) == :reader
    end

    test "the mail clients people actually use" do
      for ua <- [
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148",
            "Mozilla/5.0 (X11; Linux x86_64; rv:156.0) Gecko/20100101 Firefox/156.0",
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/114.0.0.0 Safari/537.36 Edg/114.0.1823.51"
          ] do
        assert Automated.classify(ua, 120) == :reader, "called #{ua} a machine"
      end
    end

    test "an old browser is not by itself a machine" do
      # Locked-down corporate desktops exist. Staleness alone is not evidence;
      # the timing is what gives a fleet away.
      stale = String.replace(@chrome, "155.0.0.0", "109.0.0.0")
      assert Automated.classify(stale, 400) == :reader
    end

    test "an unknown latency is not a fast one" do
      assert Automated.classify(@chrome, nil) == :reader
    end
  end

  describe "a machine" do
    test "no user agent at all" do
      assert Automated.classify(nil, 600) == {:automated, :no_user_agent}
      assert Automated.classify("  ", 600) == {:automated, :no_user_agent}
    end

    test "a library rather than a client" do
      for ua <- [
            "curl/8.4.0",
            "Go-http-client/2.0",
            "python-requests/2.31.0",
            "csuitemailer-campaign/1.0"
          ] do
        assert Automated.classify(ua, 600) == {:automated, :not_a_mail_client},
               "believed #{ua} was a person"
      end
    end

    test "a fetcher that says so inside a browser-shaped string" do
      proxy =
        "Mozilla/5.0 (Windows NT 5.1; rv:11.0) Gecko Firefox/11.0 (via ggpht.com GoogleImageProxy)"

      assert Automated.classify(proxy, 600) == {:automated, :declared_bot}

      assert Automated.classify("Mozilla/5.0 (compatible; BarracudaScanner/1.0)", 600) ==
               {:automated, :declared_bot}
    end

    test "a user agent no browser would emit" do
      # Seen in the wild on 37 hits in one campaign: two concatenated strings,
      # a 2015 Edge build, one hit per recipient, all inside three seconds.
      doubled =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/42.0.2311.135 Safari/537.36 Edge/12.246 Mozilla/5.0"

      assert Automated.classify(doubled, 600) == {:automated, :malformed_user_agent}
      assert Automated.classify("Mozilla/5.0", 600) == {:automated, :malformed_user_agent}
    end

    test "a current browser that arrived too fast to be a person" do
      # The fleet this was written for: a plausible user agent, a different
      # address each time, and a hit six seconds after delivery.
      assert Automated.classify(@chrome, 6) == {:automated, :instant}
      assert Automated.classify(@chrome, 0) == {:automated, :instant}
      assert Automated.classify(@chrome, Automated.fast_seconds()) == {:automated, :instant}
    end

    test "one second past the window is a reader" do
      assert Automated.classify(@chrome, Automated.fast_seconds() + 1) == :reader
    end

    test "a negative latency is not treated as instant" do
      # Clock skew between the delivery timestamp and the hit. Unknowable
      # rather than fast.
      assert Automated.classify(@chrome, -5) == :reader
    end
  end

  describe "payload/2" do
    test "what a reader's hit carries" do
      assert Automated.payload(@chrome, 300) == %{"automated" => false}
    end

    test "what a machine's hit carries, and why" do
      assert Automated.payload("curl/8.4.0", 300) == %{
               "automated" => true,
               "automated-reason" => "not_a_mail_client"
             }
    end
  end
end
