# frozen_string_literal: true

require "test_helper"
require "open3"
require "tmpdir"

class DeployScriptTest < ActiveSupport::TestCase
  setup do
    @script_path = Rails.root.join("bin/deploy").to_s
    @workflow_path = Rails.root.join(".github/workflows/docker-publish.yml").to_s
  end

  test "bin/deploy default platforms stay in sync with docker-publish workflow" do
    workflow = File.read(@workflow_path)
    workflow_platforms = workflow[/^\s*platforms:\s*(\S+)/, 1]
    assert_equal "linux/amd64,linux/arm64", workflow_platforms

    script = File.read(@script_path)
    assert_includes script, "PLATFORMS=\"${PLATFORMS:-#{workflow_platforms}}\""
    assert_includes script, "docker buildx build"
    refute_match(/^\s*docker build\s+-t\b/, script)
    refute_match(/^\s*docker push\b/, script)
  end

  test "bin/deploy publishes multi-arch image, verifies manifest platforms, and restarts remote compose" do
    run_with_stubbed_cli(
      active_driver: "docker-container",
      manifest_platforms: %w[linux/amd64 linux/arm64]
    ) do |status, _stdout, stderr, log_lines|
      assert status.success?, "Expected bin/deploy to succeed, stderr: #{stderr}"
      assert_includes log_lines, "docker buildx build --platform linux/amd64,linux/arm64 -t akitaonrails/frankmd:latest --push ."
      assert_includes log_lines, "docker buildx imagetools inspect akitaonrails/frankmd:latest"
      assert_equal 1, log_lines.count { |line| line.start_with?("ssh ") }
      assert_match(/docker compose pull && docker compose down && docker compose up -d/, log_lines.last)
    end
  end

  test "bin/deploy bootstraps a docker-container builder when active builder uses docker driver" do
    run_with_stubbed_cli(
      active_driver: "docker",
      named_builder_exists: false,
      manifest_platforms: %w[linux/amd64 linux/arm64]
    ) do |status, _stdout, stderr, log_lines|
      assert status.success?, "Expected bin/deploy to succeed, stderr: #{stderr}"
      assert_includes log_lines, "docker buildx create --name frankmd-multiarch --driver docker-container --bootstrap"
      assert_includes log_lines, "docker buildx build --builder frankmd-multiarch --platform linux/amd64,linux/arm64 -t akitaonrails/frankmd:latest --push ."
    end
  end

  test "bin/deploy fails closed before ssh restart if published manifest lacks an expected platform" do
    run_with_stubbed_cli(
      active_driver: "docker-container",
      manifest_platforms: %w[linux/amd64]
    ) do |status, _stdout, stderr, log_lines|
      refute status.success?, "Expected bin/deploy to fail when linux/arm64 is missing"
      assert_includes stderr, "linux/arm64"
      assert_equal 0, log_lines.count { |line| line.start_with?("ssh ") }
    end
  end

  private

  def run_with_stubbed_cli(active_driver:, manifest_platforms:, named_builder_exists: true)
    Dir.mktmpdir("deploy-script-test") do |dir|
      log_file = File.join(dir, "commands.log")
      state_file = File.join(dir, "builder_created")
      File.write(state_file, "1") if named_builder_exists

      manifest_body = manifest_platforms.map { |platform| "  Platform:    #{platform}" }.join("\n")

      write_executable(File.join(dir, "docker"), <<~BASH)
        #!/usr/bin/env bash
        set -euo pipefail
        echo "docker $*" >> "#{log_file}"
        if [ "${1:-}" = "buildx" ] && [ "${2:-}" = "inspect" ]; then
          target="${3:-}"
          if [ -z "$target" ] || [ "$target" = "--bootstrap" ]; then
            echo "Driver: #{active_driver}"
            exit 0
          fi
          if [ -f "#{state_file}" ]; then
            echo "Driver: docker-container"
            exit 0
          fi
          exit 1
        fi
        if [ "${1:-}" = "buildx" ] && [ "${2:-}" = "create" ]; then
          touch "#{state_file}"
          echo "frankmd-multiarch"
          exit 0
        fi
        if [ "${1:-}" = "buildx" ] && [ "${2:-}" = "imagetools" ] && [ "${3:-}" = "inspect" ]; then
          cat <<'EOF'
        MediaType: application/vnd.oci.image.index.v1+json
        #{manifest_body}
        EOF
          exit 0
        fi
        exit 0
      BASH

      write_executable(File.join(dir, "ssh"), <<~BASH)
        #!/usr/bin/env bash
        set -euo pipefail
        echo "ssh $*" >> "#{log_file}"
        exit 0
      BASH

      env = { "PATH" => "#{dir}:#{ENV.fetch("PATH", "")}" }
      stdout, stderr, status = Open3.capture3(env, @script_path, chdir: dir)
      log_lines = File.exist?(log_file) ? File.readlines(log_file, chomp: true) : []
      yield status, stdout, stderr, log_lines
    end
  end

  def write_executable(path, content)
    File.write(path, content)
    File.chmod(0o755, path)
  end
end
