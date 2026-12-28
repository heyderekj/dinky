cask "dinky" do
  version "2.18.1"
  sha256 "82cd5192e42b372ab8799660bb16a539cc526722e7003df5ec90b7b344a94499"

  url "https://github.com/heyderekj/dinky/releases/download/v#{version}/Dinky-#{version}.zip"
  name "Dinky"
  desc "Image, video, audio, and PDF compression utility"
  homepage "https://github.com/heyderekj/dinky"

  depends_on macos: :sequoia

  app "Dinky.app"
end
