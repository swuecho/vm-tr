class VmTr < Formula
  desc "Single-file copy-on-write Linux VMs on Apple Silicon"
  homepage "https://github.com/swuecho/vm-tr"
  version "0.6.1"
  license "MIT"

  depends_on :macos
  depends_on arch: :arm64

  url "https://github.com/swuecho/vm-tr/releases/download/v#{version}/vm-tr-v#{version}-darwin-arm64.tar.gz"
  sha256 "ad87982d5c514b7597158832517e421b7f484c07037466bb2686d1c9da6752a0"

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
