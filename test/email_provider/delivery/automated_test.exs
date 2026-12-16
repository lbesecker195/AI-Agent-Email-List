defmodule EmailProvider.Delivery.AutomatedTest do
  use ExUnit.Case, async: true

  alias EmailProvider.Delivery.Automated

  @chrome "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/155.0.0.0 Safari/537.36"
  @gmail_proxy "Mozilla/5.0 (Windows NT 5.1; rv:11.0) Gecko Firefox/11.0 (via ggpht.com GoogleImageProxy)"

  describe "a person" do
    test "a current browser, opening at a human pace" do
      assert Automated.classify(@chrome, 300) == :reader
    end

    test "the mail clients people actually use" do
      for ua <- [
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148",
            "Mozilla/5.0 (X11; Linux x86_64; rv:156.0) Gecko/20100101 Firefox/156.0",
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/114.0.0.0 Safari/537.36 Edg/114.0.1823.51",
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/155.0.0.0 Safari/537.36 Edg/155.0.0.0"
          ] do
        assert Automated.classify(ua, 1800) == :reader, "called #{ua} a machine"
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

    test "the image proxy a webmail provider fetches through" do
      # Gmail and Yahoo never let a sender's server see the recipient: they
      # fetch the image themselves, when the message is displayed, and serve
      # a cached copy. The fetch is the recipient opening their mail, one
      # step removed. Calling it a machine cost us every open from Gmail and
      # Google Workspace, which on a business list is most of them - and it
      # showed as a reader click rate above the reader open rate, which
      # nothing honest produces.
      for ua <- [
            @gmail_proxy,
            "Mozilla/5.0 (compatible; YahooMailProxy; https://help.yahoo.com/kb/yahoo-mail-proxy-SLN28749.html)"
          ] do
        assert Automated.classify(ua, 600) == :reader, "called #{ua} a machine"
      end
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
      assert Automated.classify("Mozilla/5.0 (compatible; BarracudaScanner/1.0)", 600) ==
               {:automated, :declared_bot}

      # The link checkers in front of corporate mail are still machines. Only
      # the two webmail image proxies moved, and only because their fetch
      # happens when somebody looks.
      for ua <- [
            "Mozilla/5.0 (Windows NT 10.0) AppleWebKit/537.36 Chrome/120 Safari/537.36 (safelinks)",
            "Mozilla/5.0 (Windows NT 10.0) mimecast-link-protection",
            "Mozilla/5.0 (compatible; proofpoint-urldefense)"
          ] do
        assert Automated.classify(ua, 600) == {:automated, :declared_bot},
               "believed #{ua} was a person"
      end
    end

    test "a display proxy that fetched before anybody could have looked" do
      # The timing rule still applies to the webmail proxies: a pixel fetched
      # seconds after delivery was not fetched by somebody reading.
      assert Automated.classify(@gmail_proxy, 3) == {:automated, :instant}
    end

    test "a user agent no browser would emit" do
      # Seen in the wild on 37 hits in one campaign: two concatenated strings,
      # a 2015 Edge build, one hit per recipient, all inside three seconds.
      doubled =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/42.0.2311.135 Safari/537.36 Edge/12.246 Mozilla/5.0"

      assert Automated.classify(doubled, 600) == {:automated, :malformed_user_agent}
      assert Automated.classify("Mozilla/5.0", 600) == {:automated, :malformed_user_agent}
    end

    test "a crawler that says where to complain about it" do
      # Real string, counted as a reader by the first version of this module:
      # VirusTotal detonating a link, an hour after delivery, from a user
      # agent that announces itself twice over.
      virustotal =
        "Mozilla/5.0 (Linux; Android 13; Pixel 4a (5G) Build/TQ2A.230505.002; wv) " <>
          "AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 Chrome/112.0.5615.136 " <>
          "Mobile Safari/537.36 GoogleApp/14.16.27.29.arm64 AppEngine-Google; " <>
          "(+http://code.google.com/appengine; appid: s~virustotalcloud)"

      assert Automated.classify(virustotal, 3607) == {:automated, :declared_bot}
    end

    test "a user agent that contradicts itself about which browser it is" do
      # Edge moved to Chromium at 79 and to the `Edg/` token with it, so
      # legacy `Edge/` beside Chrome 125 is a string no browser has emitted.
      # Real, and an hour after delivery, so timing would never have caught it.
      incoherent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) " <>
          "Chrome/125.0.6422.60 Safari/537.36 Edge/12.246"

      assert Automated.classify(incoherent, 3710) == {:automated, :malformed_user_agent}
    end

    test "the rule is precise enough to leave real EdgeHTML alone" do
      # EdgeHTML's own user agent really did carry Chrome/42, which is older
      # than the Chromium switch, so this pairing is coherent and the rule
      # must not fire on it. Dated, not dishonest.
      real_edge =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) " <>
          "Chrome/42.0.2311.135 Safari/537.36 Edge/12.246"

      assert Automated.classify(real_edge, 3600) == :reader
    end

    test "a pixel fetched too fast to have been looked at" do
      # The fleet this was written for: a plausible user agent, a different
      # address each time, and a hit six seconds after delivery.
      assert Automated.classify(@chrome, 6, :open) == {:automated, :instant}
      assert Automated.classify(@chrome, 0, :open) == {:automated, :instant}

      assert Automated.classify(@chrome, Automated.fast_seconds(), :open) ==
               {:automated, :instant}
    end

    test "one second past the window is a reader" do
      assert Automated.classify(@chrome, Automated.fast_seconds() + 1, :open) == :reader
    end

    test "a negative latency is not treated as instant" do
      # Clock skew between the delivery timestamp and the hit. Unknowable
      # rather than fast.
      assert Automated.classify(@chrome, -5) == :reader
    end
  end

  describe "a quick click is a person, not a machine" do
    test "timing never condemns a click" do
      # The correction this module most needed. Measured against 274 clicks:
      # the quick ones came from 86 recipients at 1.7 each, on 14 different
      # Chrome builds, from the same egress addresses as the gateway that had
      # prefetched the images - which is where the recipient sits. Calling
      # them machines discarded most of the real clicks on the campaign.
      for latency <- [0, 1, 6, 31, 93, 120] do
        assert Automated.classify(@chrome, latency, :click) == :reader,
               "called a click #{latency}s after delivery a machine"
      end
    end

    test "but a click still answers to its user agent" do
      # What catches the sandbox that works through every link an hour later,
      # since timing cannot.
      assert Automated.classify("curl/8.4.0", 3600, :click) ==
               {:automated, :not_a_mail_client}

      assert Automated.classify("Mozilla/5.0 (compatible; ProofpointScanner)", 3600, :click) ==
               {:automated, :declared_bot}
    end

    test "the same instant hit is read differently for an open and a click" do
      assert Automated.classify(@chrome, 3, :open) == {:automated, :instant}
      assert Automated.classify(@chrome, 3, :click) == :reader
    end

    test "an open is what you get if you do not say" do
      assert Automated.classify(@chrome, 3) == {:automated, :instant}
    end
  end

  describe "payload/3" do
    test "what a reader's hit carries" do
      assert Automated.payload(@chrome, 300) == %{"automated" => false}
    end

    test "what a machine's hit carries, and why" do
      assert Automated.payload("curl/8.4.0", 300) == %{
               "automated" => true,
               "automated-reason" => "not_a_mail_client"
             }
    end

    test "the kind of hit reaches the verdict" do
      assert Automated.payload(@chrome, 3, :click) == %{"automated" => false}

      assert Automated.payload(@chrome, 3, :open) == %{
               "automated" => true,
               "automated-reason" => "instant"
             }
    end
  end
end
