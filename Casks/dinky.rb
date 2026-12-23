cask "dinky" do
  version "2.18.0"
  sha256 "67626a4a2db893de8cee19b3fdd0feb1dad0d42faf132e0e1a173d25dc8032f3"

  url "https://github.com/heyderekj/dinky/releases/download/v#{version}/Dinky-#{version}.zip"
  name "Dinky"
  desc "Image, video, audio, and PDF compression utility"
  homepage "https://github.com/heyderekj/dinky"

  depends_on macos: :sequoia

  app "Dinky.app"
end
