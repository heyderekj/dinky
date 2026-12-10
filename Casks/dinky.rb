cask "dinky" do
  version "2.17.1"
  sha256 "45979e417074edf78ca504d47676d93eeced47f36e63b3ee82029bc2c94b4f14"

  url "https://github.com/heyderekj/dinky/releases/download/v#{version}/Dinky-#{version}.zip"
  name "Dinky"
  desc "Image, video, audio, and PDF compression utility"
  homepage "https://github.com/heyderekj/dinky"

  depends_on macos: :sequoia

  app "Dinky.app"
end
