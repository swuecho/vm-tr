class VmTr < Formula
  desc "Single-file copy-on-write Linux VMs on Apple Silicon"
  homepage "https://github.com/swuecho/vm-tr"
  version "0.4.0"
  license "MIT"

  depends_on :macos
  depends_on arch: :arm64

  url "https://github.com/swuecho/vm-tr/releases/download/v#{version}/vm-tr-v#{version}-darwin-arm64.tar.gz"
  sha256 "868cfb5220bd49ef11e31117de912a3d41ff2d321cf62c505c619ee91354c085"

  def install
    bin.install "bin/vm-tr"
    (share/"vm-tr").install "share/vm-tr/vmlinuz"
    (share/"vm-tr").install "share/vm-tr/initrd.img"
    (share/"vm-tr").install "share/vm-tr/alpine.vmtr"
    (share/"vm-tr").install "share/vm-tr/vm-tr.entitlements"

    system "codesign", "--force", "--sign", "-",
           "--entitlements", "#{share}/vm-tr/vm-tr.entitlements",
           "#{bin}/vm-tr"
  end

  test do
    assert_match version.to_s, shell_output("#{bin}/vm-tr --version")
    system "#{bin}/vm-tr", "init", testpath/"test.vmtr", "--size", "64M"
    system "#{bin}/vm-tr", "fsck", testpath/"test.vmtr"
  end
end
