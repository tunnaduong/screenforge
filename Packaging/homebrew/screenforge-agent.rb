# Homebrew formula for the ScreenForge agent (runs on the Mac you want to control).
# Release URL and checksum are filled in when the release is published.
class ScreenforgeAgent < Formula
  desc "Remote-desktop agent: streams H.264/HEVC video and accepts input from ScreenForge clients"
  homepage "https://github.com/tunnaduong/screenforge" # TODO: real repository
  url "https://github.com/tunnaduong/screenforge/releases/download/v0.1.0/screenforge-agent-0.1.0-macos-universal.tar.gz" # TODO
  sha256 "1feebccde9bd968ac7930bd6623a2332065024d66f6717c263f2ebfec5530340"
  license "MIT"
  version "0.1.0"

  depends_on :macos => :sonoma

  def install
    bin.install "screenforge-agent"
    doc.install "LICENSE"
  end

  service do
    run [opt_bin/"screenforge-agent"]
    keep_alive true
    log_path var/"log/screenforge-agent.log"
    error_log_path var/"log/screenforge-agent.log"
  end

  def caveats
    <<~EOS
      Grant Screen Recording and Accessibility to the app that runs screenforge-agent
      (System Settings → Privacy & Security), then start it:
        screenforge-agent
      Pair each client by approving the 6-digit code shown on both devices.
    EOS
  end

  test do
    assert_match "screenforge-agent", shell_output("#{bin}/screenforge-agent --help")
  end
end
