# frozen_string_literal: true

require 'minitest/autorun'
require 'yaml'
require 'tmpdir'
require 'fileutils'
require 'open3'
require 'json'
require 'rbconfig'
require_relative 'collect_stable_packages'

class ReleaseWorkflowTest < Minitest::Test
  WORKFLOW = YAML.load_file(File.expand_path('../.github/workflows/release.yml', __dir__))
  JOB = WORKFLOW.fetch('jobs').fetch('release')
  STEPS = JOB.fetch('steps')

  def step(name) = STEPS.find { |entry| entry['name'] == name }
  def index(name) = STEPS.index(step(name))

  def test_publication_and_retirement_share_a_cross_version_lock_and_signing_gate
    assert_equal 'solco-published-releases', JOB.fetch('concurrency').fetch('group')
    assert_equal false, JOB.fetch('concurrency').fetch('cancel-in-progress')
    assert_equal 'release-signing', JOB.fetch('environment')
    assert_equal 'write', WORKFLOW.fetch('permissions').fetch('contents')
    assert_equal({'contents' => 'write', 'actions' => 'write'}, JOB.fetch('permissions'))
    refute WORKFLOW.fetch('permissions').key?('actions'), 'artifact deletion permission belongs only to the approved publishing job'
  end

  def test_early_version_guard_precedes_private_source_and_all_build_jobs
    prepare = WORKFLOW.fetch('jobs').fetch('prepare').fetch('steps')
    guard = prepare.find { |entry| entry['name'] == 'Reject superseded versions before building packages' }
    private_source = prepare.find { |entry| entry.dig('with', 'repository') == 'crmne/solco' }
    assert_operator prepare.index(guard), :<, prepare.index(private_source)
    assert_equal 'ruby .release-policy/scripts/release_retention.rb check-publication --tag "$RELEASE_TAG"', guard.fetch('run')
    %w[build macos].each { |name| assert_equal 'prepare', WORKFLOW.fetch('jobs').fetch(name).fetch('needs') }
    policy = prepare.find { |entry| entry['name'] == 'Check out public policy before building' }.fetch('with')
    assert_equal '${{ github.sha }}', policy.fetch('ref')
    assert_equal false, policy.fetch('persist-credentials')
    assert_includes step('Publish public binary release').fetch('run'), 'check-publication --tag "$RELEASE_TAG"'
  end

  def test_packages_expire_in_one_day_but_verification_manifests_are_preserved
    uploads = %w[build macos].flat_map do |name|
      WORKFLOW.fetch('jobs').fetch(name).fetch('steps').select { |entry| entry['uses'] == 'actions/upload-artifact@v7' }
    end
    assert_equal 5, uploads.size
    uploads.each { |entry| assert_equal 1, entry.fetch('with').fetch('retention-days') }
    audit = step('Save the exact package artifact retirement inventory').fetch('with')
    assert_equal 90, audit.fetch('retention-days')
    assert_equal 'package-artifact-retirement-${{ env.RELEASE_TAG }}', audit.fetch('name')
    assert_equal 'release-retirement-${{ env.RELEASE_TAG }}', step('Save the exact verified retirement inventory').fetch('with').fetch('name')
  end

  def test_macos_reclaims_only_compiler_output_before_packaging_with_pinned_public_policy
    steps = WORKFLOW.fetch('jobs').fetch('macos').fetch('steps')
    names = steps.map { |entry| entry['name'] }
    cleanup = steps.fetch(names.index('Preserve final macOS runtime and reclaim compiler space'))
    %w[alpha stable].each do |kind|
      assert_operator names.index("Build #{kind == 'alpha' ? 'private alpha' : kind}"), :<, names.index(cleanup['name'])
    end
    assert_operator names.index(cleanup['name']), :<, names.index('App bundle')
    assert_includes cleanup.fetch('run'), 'ruby .release-policy/scripts/preserve_macos_runtime.rb "$GITHUB_WORKSPACE" "$MAC_TARGET"'
    assert_equal 2, cleanup.fetch('run').scan('df -h . "$RUNNER_TEMP"').size
    assert_equal 2, cleanup.fetch('run').scan('du -sh target').size
    policy = steps.fetch(names.index('Check out macOS runner maintenance policy')).fetch('with')
    assert_equal 'crmne/solco-releases', policy.fetch('repository')
    assert_equal '${{ github.sha }}', policy.fetch('ref')
    assert_equal '.release-policy', policy.fetch('path')
    assert_equal false, policy.fetch('persist-credentials')
    refute cleanup.key?('if'), 'both stable and alpha builds need room for DMG packaging'
  end

  def test_universal_mac_app_also_ships_under_the_apple_silicon_names
    steps = WORKFLOW.fetch('jobs').fetch('macos').fetch('steps')
    names = steps.map { |entry| entry['name'] }
    choose = steps.fetch(names.index('Choose the Mac build')).fetch('run')
    assert_includes choose, 'if [ -f scripts/macos_universal.rb ]'
    assert_includes choose, 'MAC_PACKAGE=macos-universal'
    assert_includes choose, 'MAC_PACKAGE=macos-arm64'
    assert_operator names.index('Choose the Mac build'), :<, names.index('Build private alpha')
    copy = steps.fetch(names.index('Publish the universal image under the Apple silicon name too'))
    assert_equal "env.MAC_PACKAGE == 'macos-universal'", copy.fetch('if')
    assert_includes copy.fetch('run'), 'cp "$image" "dist/solco-${RELEASE_TAG}-macos-arm64.dmg"'
    portable = steps.fetch(names.index('Sign, notarize and archive portable Mac code')).fetch('run')
    assert_includes portable, 'tar czf "dist/$legacy.tar.gz"'
    upload = steps.rindex { |entry| entry['uses']&.start_with?('actions/upload-artifact') }
    assert_operator names.index('Sign, notarize and archive portable Mac code'), :<, upload
    assert_equal 'application-${{ env.MAC_PACKAGE }}', steps.fetch(upload).fetch('with').fetch('name')
  end

  def test_artifact_deletion_follows_verified_publication_and_saved_exact_inventory
    names = ['Retire only the verified older application releases',
             'Verify published downloads and plan package artifact retirement',
             'Save the exact package artifact retirement inventory',
             'Retire only the verified release package artifacts']
    assert_equal names.map { |name| index(name) }.sort, names.map { |name| index(name) }
    names.drop(1).each { |name| refute step(name).key?('if'), 'a failed verification must stop deletion' }
    plan, apply = step(names[1]).fetch('run'), step(names[3]).fetch('run')
    assert_includes plan, 'release_artifact_retention.rb plan'
    assert_includes apply, 'release_artifact_retention.rb apply'
    %w[--tag --directory --public-key --manifest --publishing-run].each do |option|
      assert_equal plan[/#{option} (.*)/, 1], apply[/#{option} (.*)/, 1]
    end
    assert_includes apply, '--publishing-run "$GITHUB_RUN_ID"'
  end

  def test_all_linux_packages_are_staged_before_checksums_and_signing
    assert_operator index('Verify the complete native alpha package set'), :<, index('Checksums')
    assert_operator index('Build stable Linux packages before signing the full download set'), :<, index('Checksums')
    assert_operator index('Checksums'), :<, index('Sign checksums')
    assert_operator index('Sign checksums'), :<, index('Publish public binary release')
    stable = step('Build stable Linux packages before signing the full download set').fetch('run')
    assert_includes stable, 'build --version "$VERSION"'
    refute_includes stable, '--release'
    refute STEPS.any? { |entry| entry.fetch('run', '').include?('native-packages publish') }
  end

  # beta.13's x86-64 download was built on ubuntu-latest once it meant 26.04,
  # linked glibc 2.43 and didn't start on Ubuntu 24.04 (Solco ADR 0407).
  def test_linux_builds_run_on_the_oldest_supported_ubuntu_and_check_glibc_before_archiving
    build = WORKFLOW.fetch('jobs').fetch('build')
    linux = build.fetch('strategy').fetch('matrix').fetch('include').select { |entry| entry['target'].end_with?('-linux-gnu') }
    assert_equal({'x86_64-unknown-linux-gnu' => 'ubuntu-24.04', 'aarch64-unknown-linux-gnu' => 'ubuntu-24.04-arm'},
                 linux.to_h { |entry| [entry.fetch('target'), entry.fetch('os')] })
    package = build.fetch('steps').find { |entry| entry['name'] == 'Package' }.fetch('run')
    check = package.index('ruby scripts/linux_runtime.rb verify "dist/$name"')
    assert check, 'the Package step checks the staged Linux tree against the glibc floor'
    assert_operator check, :<, package.index('tar czf "$name.tar.gz" "$name"')
    assert_operator package.index('cp "$release/solco" "dist/$name/"'), :<, check
    assert_operator package.index('"$release"/*.so'), :<, check
  end

  def test_pkgs_plenty_is_publishes_after_the_release_behind_its_variable_and_environment
    hosted = WORKFLOW.fetch('jobs').fetch('hosted-repositories')
    assert_equal %w[prepare release], hosted.fetch('needs')
    assert_equal "vars.PUBLISH_HOSTED == 'true'", hosted.fetch('if')
    assert_equal 'linux-repositories', hosted.fetch('environment')
    assert_equal({'contents' => 'read'}, hosted.fetch('permissions'))
    keep = step('Keep the packages for the hosted repositories')
    assert_equal "vars.PUBLISH_HOSTED == 'true'", keep.fetch('if')
    assert_operator index('Verify the complete native alpha package set'), :<, index(keep.fetch('name'))
    assert_operator index('Build stable Linux packages before signing the full download set'), :<, index(keep.fetch('name'))
    # The unsigned build, before the RPMs in dist/ are signed for the release.
    assert_operator index(keep.fetch('name')), :<, index('Sign the RPM packages')
    assert_includes keep.dig('with', 'path'), 'native-packages-complete'
    assert_includes keep.dig('with', 'path'), 'stable-linux-packages'
    steps = hosted.fetch('steps')
    source = steps.find { |entry| entry.dig('with', 'repository') == 'crmne/solco' }.fetch('with')
    assert_equal '${{ needs.prepare.outputs.source_sha }}', source.fetch('ref')
    assert_equal 'hosted-repository-packages', steps.find { |entry| entry['uses']&.start_with?('actions/download-artifact') }.dig('with', 'name')
    publish = steps.find { |entry| entry['name'] == 'Publish hosted repositories' }
    %w[NATIVE_PACKAGES_GPG_KEY NATIVE_PACKAGES_GPG_PASSPHRASE AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY].each do |name|
      assert_equal "${{ secrets.#{name} }}", publish.dig('env', name)
    end
    assert_includes publish.fetch('run'), '--to apt,dnf,pacman'
  end

  # A stable release publishes its Linux build, a prerelease the complete
  # build, which native-packages verifies with every target.
  def test_hosted_publish_selects_the_targets_its_build_holds
    publish = WORKFLOW.fetch('jobs').fetch('hosted-repositories').fetch('steps')
                      .find { |entry| entry['name'] == 'Publish hosted repositories' }.fetch('run')
    Dir.mktmpdir('solco-hosted-') do |root|
      bin = File.join(root, 'bin')
      Dir.mkdir(bin)
      calls = File.join(root, 'calls.jsonl')
      File.write(File.join(bin, 'native-packages'), "#!#{RbConfig.ruby}
require 'json'
" \
        "File.open(ENV.fetch('QA_CALLS'), 'a') { |file| file.puts(JSON.generate(ARGV + [ENV.key?('NATIVE_PACKAGES_GPG_PASSPHRASE')])) }\n")
      File.chmod(0o755, File.join(bin, 'native-packages'))
      environment = {'PATH' => "#{bin}#{File::PATH_SEPARATOR}#{ENV.fetch('PATH')}", 'QA_CALLS' => calls,
                     'RUNNER_TEMP' => '/runner', 'NATIVE_PACKAGES_GPG_KEY' => 'key', 'NATIVE_PACKAGES_GPG_PASSPHRASE' => '',
                     'AWS_ACCESS_KEY_ID' => 'id', 'AWS_SECRET_ACCESS_KEY' => 'secret'}
      %w[false true].each do |alpha|
        _, error, status = Open3.capture3(environment.merge('PRIVATE_ALPHA' => alpha), 'bash', '-c', publish, chdir: root)
        assert status.success?, error
      end
      common = %w[--config native-packages.yaml publish --from /runner/hosted-repository-packages --to apt,dnf,pacman]
      assert_equal [common + %w[--target linux-amd64 --target linux-arm64] + [false], common + [false]],
                   File.readlines(calls).map { |line| JSON.parse(line) }

      output, status = Open3.capture2e(environment.merge('PRIVATE_ALPHA' => 'true', 'AWS_SECRET_ACCESS_KEY' => ''),
                                       'bash', '-c', publish, chdir: root)
      refute status.success?
      assert_includes output, 'Set the secrets AWS_SECRET_ACCESS_KEY'
      assert_equal 2, File.readlines(calls).size
    end
  end

  def test_verification_and_saved_inventory_precede_retirement
    names = ['Publish public binary release', 'Verify published downloads and plan older release retirement',
             'Save the exact verified retirement inventory', 'Retire only the verified older application releases']
    assert_equal names.map { |name| index(name) }.sort, names.map { |name| index(name) }
    names.drop(1).each { |name| refute step(name).key?('if'), 'failure must prevent subsequent retirement steps' }
    plan = step(names[1]).fetch('run')
    apply = step(names[3]).fetch('run')
    assert_includes plan, 'release_retention.rb plan'
    assert_includes apply, 'release_retention.rb apply'
    %w[--tag --directory --public-key --manifest].each do |option|
      assert_equal plan[/#{option} (.*)/, 1], apply[/#{option} (.*)/, 1]
    end
  end

  def test_linux_repositories_move_to_the_new_release_before_older_ones_go
    linux = 'Point the Linux repositories at the new release'
    assert_operator index('Publish public binary release'), :<, index(linux)
    assert_operator index(linux), :<, index('Retire only the verified older application releases')
    assert_operator index(linux), :<, index('Retire only the verified release package artifacts')
    refute step(linux).key?('if'), 'a failed update must stop retirement'
    refute step(linux).key?('continue-on-error')
    assert_equal './.release-policy/.github/actions/linux-repositories', step(linux).fetch('uses')
    assert_equal 'assets/update-public-key.hex', step(linux).dig('with', 'public-key')
    action = YAML.load_file(File.expand_path('../.github/actions/linux-repositories/action.yml', __dir__))
    runs = action.dig('runs', 'steps').map { |entry| entry['run'].to_s }.join("\n")
    %w[linux_repositories.rb\ update linux_repositories.rb\ commit linux_repositories.rb\ pkgbuild makepkg\ --printsrcinfo].each do |command|
      assert_includes runs, command.delete('\\')
    end
  end

  def test_rpms_are_signed_reproducibly_before_the_checksums
    sign = 'Sign the RPM packages'
    assert_operator index('Verify the complete native alpha package set'), :<, index(sign)
    assert_operator index('Build stable Linux packages before signing the full download set'), :<, index(sign)
    assert_operator index(sign), :<, index('Checksums')
    run = step(sign).fetch('run')
    assert_includes run, '--faked-system-time'
    assert_includes run, 'git log -1 --format=%ct'
    assert_includes run, 'rpmkeys --dbpath "$dbpath" --checksig'
    assert_equal '${{ secrets.LINUX_REPOSITORY_SIGNING_KEY }}', step(sign).dig('env', 'LINUX_REPOSITORY_SIGNING_KEY')
  end

  def test_windows_code_is_signed_before_it_is_packed
    build = WORKFLOW.fetch('jobs').fetch('build')
    steps = build.fetch('steps')
    at = ->(name) { steps.index { |entry| entry['name'] == name } or flunk("missing #{name}") }
    assert_equal "${{ matrix.os == 'windows-latest' && 'windows-signing' || '' }}", build.fetch('environment')
    assert_equal({'contents' => 'read', 'id-token' => 'write'}, build.fetch('permissions'))
    refute_includes steps[at.call('Package')].fetch('run'), '7z a'
    order = ['Package', 'Check whether this build signs Windows code', 'Sign in to Azure for code signing',
             "Sign Solco's Windows program and libraries", 'Archive the Windows portable copy',
             'Build Windows installer', 'Sign the Windows installers', 'Build verified native alpha packages']
    assert_equal order.map(&at).sort, order.map(&at)
    assert_includes steps[at.call('Archive the Windows portable copy')].fetch('run'), '7z a'
    ["Sign Solco's Windows program and libraries", 'Sign the Windows installers'].each do |name|
      assert_equal "steps.signing.outputs.enabled == 'true'", steps[at.call(name)].fetch('if').split(' && ').first
    end
  end

  def test_policy_source_is_the_public_workflow_revision_without_saved_credentials
    policy = step('Check out public release policy').fetch('with')
    assert_equal 'crmne/solco-releases', policy.fetch('repository')
    assert_equal '${{ github.sha }}', policy.fetch('ref')
    assert_equal '.release-policy', policy.fetch('path')
    assert_equal false, policy.fetch('persist-credentials')
  end

  def test_rebuilding_a_retired_tag_cannot_recreate_or_upload_downloads
    Dir.mktmpdir('solco-retired-publication-') do |root|
      FileUtils.mkdir_p(File.join(root, '.release-policy/scripts'))
      FileUtils.cp(File.join(__dir__, 'release_retention.rb'), File.join(root, '.release-policy/scripts'))
      bin = File.join(root, 'bin')
      Dir.mkdir(bin)
      calls = File.join(root, 'gh-calls.jsonl')
      File.write(File.join(bin, 'gh'), "#!#{RbConfig.ruby}\n" + <<~'RUBY')
        require 'json'
        File.open(ENV.fetch('QA_GH_CALLS'), 'a') { |file| file.puts(JSON.generate(ARGV)) }
        abort 'Unexpected publication mutation' unless ARGV ==
          ['api', 'repos/crmne/solco-releases/releases?per_page=100', '--paginate', '--slurp']
        puts JSON.generate([[{'tag_name' => 'v0.8.0-alpha.1', 'draft' => false}]])
      RUBY
      File.chmod(0o755, File.join(bin, 'gh'))
      command = step('Publish public binary release').fetch('run')
                    .gsub('${{ needs.prepare.outputs.private_alpha }}', 'true')
                    .gsub('${{ env.VERSION }}', '0.7.0-alpha.1')
      environment = {'RELEASE_TAG' => 'v0.7.0-alpha.1', 'VERSION' => '0.7.0-alpha.1',
                     'GITHUB_REPOSITORY' => 'crmne/solco-releases', 'QA_GH_CALLS' => calls,
                     'PATH' => "#{bin}#{File::PATH_SEPARATOR}#{ENV.fetch('PATH')}"}
      _, error, status = Open3.capture3(environment, 'bash', '-euo', 'pipefail', '-c', command, chdir: root)
      refute status.success?
      assert_includes error, 'A newer application release exists: v0.8.0-alpha.1'
      assert_equal [['api', 'repos/crmne/solco-releases/releases?per_page=100', '--paginate', '--slurp']],
                   File.readlines(calls).map { |line| JSON.parse(line) }
    end
  end

  def test_stable_notes_are_copied_exactly_from_committed_file
    Dir.mktmpdir('solco-stable-notes-') do |root|
      FileUtils.mkdir_p(File.join(root, 'packaging/release-notes'))
      notes = "Reviewed release notes. `$(touch unwanted)` remains text.\n"
      File.write(File.join(root, 'packaging/release-notes/v0.8.0.md'), notes)
      command = step('Release notes').fetch('run').gsub('${{ needs.prepare.outputs.private_alpha }}', 'false')
      _, error, status = Open3.capture3({'RELEASE_TAG' => 'v0.8.0'}, 'bash', '-c', command, chdir: root)
      assert status.success?, error
      assert_equal notes, File.read(File.join(root, 'release-notes.md'))
      refute File.exist?(File.join(root, 'unwanted'))
      File.unlink(File.join(root, 'packaging/release-notes/v0.8.0.md'))
      _, _, status = Open3.capture3({'RELEASE_TAG' => 'v0.8.0'}, 'bash', '-c', command, chdir: root)
      refute status.success?, 'missing reviewed notes must block publication'
    end
  end

  def test_prepare_rejects_missing_stable_notes_before_builds
    prepare = WORKFLOW.fetch('jobs').fetch('prepare').fetch('steps').find { |entry| entry['id'] == 'inputs' }.fetch('run')
    assert_operator prepare.index('Missing committed stable release notes'), :<, prepare.index("File.open(ENV.fetch('GITHUB_OUTPUT')")
  end

  class VerifiedBuild
    def initialize(manifest) = @manifest = manifest
    def verify(_input, ids:)
      raise 'Expected complete Linux packages' unless ids == %w[linux-amd64 linux-arm64]
      @manifest
    end
  end

  def with_native_packages
    Dir.mktmpdir('solco-stable-packages-') do |root|
      input, destination = File.join(root, 'build'), File.join(root, 'dist')
      FileUtils.mkdir_p([input, destination])
      entries = %w[solco_0.8.0_amd64.deb solco_0.8.0_arm64.deb solco-0.8.0-1.x86_64.rpm solco-0.8.0-1.aarch64.rpm].map do |name|
        File.write(File.join(input, name), "package #{name}")
        {'path' => name, 'format' => name[/(deb|rpm)\z/], 'sha256' => Digest::SHA256.file(File.join(input, name)).hexdigest}
      end
      manifest = {'version' => '0.8.0', 'packages' => entries}
      yield input, destination, manifest, VerifiedBuild.new(manifest)
    end
  end

  def test_stable_packages_collect_only_verified_manifest_files
    with_native_packages do |input, destination, manifest, builder|
      File.write(File.join(input, 'build.json'), 'private packaging metadata must not ship')
      assert_equal 4, Solco::StablePackages.collect(input, destination, '0.8.0', builder: builder)
      assert_equal manifest.fetch('packages').map { |p| p.fetch('path') }.sort, Dir.children(destination).sort
      manifest.fetch('packages').each do |entry|
        assert_equal entry.fetch('sha256'), Digest::SHA256.file(File.join(destination, entry.fetch('path'))).hexdigest
      end
    end
  end

  # Sources with an Arch target build it for the pacman repository only.
  def test_arch_packages_are_not_collected_as_release_downloads
    with_native_packages do |input, destination, manifest, builder|
      name = 'solco-0.8.0-1-x86_64.pkg.tar.zst'
      File.write(File.join(input, name), 'arch package')
      manifest.fetch('packages') << {'path' => name, 'format' => 'archlinux',
                                     'sha256' => Digest::SHA256.file(File.join(input, name)).hexdigest}
      assert_equal 4, Solco::StablePackages.collect(input, destination, '0.8.0', builder: builder)
      refute_includes Dir.children(destination), name
    end
  end

  def test_existing_destination_is_never_overwritten
    with_native_packages do |input, destination, manifest, builder|
      path = File.join(destination, manifest.fetch('packages').first.fetch('path'))
      File.write(path, 'keep the existing archive')
      assert_raises(Errno::EEXIST) { Solco::StablePackages.collect(input, destination, '0.8.0', builder: builder) }
      assert_equal 'keep the existing archive', File.read(path)
    end
  end

  def test_wrong_native_version_and_changed_bytes_fail
    with_native_packages do |input, destination, manifest, builder|
      assert_raises(RuntimeError) { Solco::StablePackages.collect(input, destination, '0.9.0', builder: builder) }
      assert_empty Dir.children(destination)
      File.write(File.join(input, manifest.fetch('packages').first.fetch('path')), 'changed after verification')
      error = assert_raises(RuntimeError) { Solco::StablePackages.collect(input, destination, '0.8.0', builder: builder) }
      assert_match(/checksum differs/, error.message)
    end
  end
end
