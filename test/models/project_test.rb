require "test_helper"

class ProjectTest < ActiveSupport::TestCase
  setup do
    Current.user = users(:one)
    # Pin the workspace to a fresh tmpdir so containment assertions don't
    # depend on the host's storage/workspace layout. `realpath` resolves the
    # macOS /var → /private/var symlink, so we store the resolved form and use
    # it as the canonical in-workspace directory for the valid-path tests.
    @prev_home = Rails.application.config.x.mop_home
    @home = File.realpath(Dir.mktmpdir)
    Rails.application.config.x.mop_home = @home
  end

  teardown do
    Rails.application.config.x.mop_home = @prev_home
    FileUtils.rm_rf(@home)
  end

  test "valid with name + slug + absolute existing in-workspace working_directory" do
    p = Project.new(name: "Demo", working_directory: @home)
    assert_predicate p, :valid?, p.errors.full_messages.inspect
  end

  test "valid when working_directory is a subdirectory of the workspace" do
    sub = File.join(@home, "nested", "repo")
    FileUtils.mkdir_p(sub)
    p = Project.new(name: "Sub", working_directory: sub)
    assert_predicate p, :valid?, p.errors.full_messages.inspect
  end

  test "derives slug from name" do
    p = Project.new(name: "Some Repo Name!", working_directory: @home)
    p.valid?
    assert_equal "some-repo-name", p.slug
  end

  test "requires name + working_directory" do
    p = Project.new
    assert_not p.valid?
    assert_includes p.errors[:name], "can't be blank"
    assert_includes p.errors[:working_directory], "can't be blank"
  end

  test "rejects relative working_directory" do
    p = Project.new(name: "X", working_directory: "tmp/x")
    assert_not p.valid?
    assert_includes p.errors[:working_directory], "must be an absolute path"
  end

  test "rejects non-existent working_directory" do
    p = Project.new(name: "X", working_directory: "/var/__missing__#{SecureRandom.hex(8)}")
    assert_not p.valid?
    assert_includes p.errors[:working_directory], "is not an existing directory"
  end

  test "rejects null byte in working_directory" do
    p = Project.new(name: "X", working_directory: "/tmp/\0evil")
    assert_not p.valid?
    assert_includes p.errors[:working_directory], "is invalid"
  end

  test "rejects an existing directory outside the workspace" do
    outside = File.realpath(Dir.mktmpdir)
    p = Project.new(name: "Escape", working_directory: outside)
    assert_not p.valid?
    assert(p.errors[:working_directory].any? { |m| m.include?("inside the workspace") },
      p.errors.full_messages.inspect)
  ensure
    FileUtils.rm_rf(outside) if outside
  end

  test "rejects a symlink inside the workspace that points outside it" do
    outside = File.realpath(Dir.mktmpdir)
    link = File.join(@home, "escape_link")
    File.symlink(outside, link)
    p = Project.new(name: "Symlink", working_directory: link)
    assert_not p.valid?
    assert(p.errors[:working_directory].any? { |m| m.include?("inside the workspace") },
      p.errors.full_messages.inspect)
  ensure
    FileUtils.rm_rf(outside) if outside
  end

  test "rejects a path that traverses out of the workspace via .." do
    # @home/.. is the existing parent tmp directory, which lives outside the
    # workspace — realpath collapses the traversal and containment rejects it.
    traversed = File.join(@home, "..")
    p = Project.new(name: "Traverse", working_directory: traversed)
    assert_not p.valid?
    assert(p.errors[:working_directory].any? { |m| m.include?("inside the workspace") },
      p.errors.full_messages.inspect)
  end

  test "slug must be unique per user" do
    Project.create!(name: "Alpha", working_directory: @home)
    dup = Project.new(name: "Alpha", working_directory: @home)
    assert_not dup.valid?
    assert_includes dup.errors[:slug], "has already been taken"
  end

  test "two users can share a slug" do
    Project.create!(name: "Foo", working_directory: @home)
    Current.user = users(:two)
    p2 = Project.create!(name: "Foo", working_directory: @home)
    assert_predicate p2, :persisted?
  end

  test "only one default project per user" do
    # users(:admin) has only the fixture default and no runtime children,
    # so we can drop it cleanly and re-create from scratch in this test.
    users(:admin).projects.destroy_all
    Current.user = users(:admin)
    Project.create!(name: "Primary", working_directory: @home, default: true)
    duplicate = Project.new(name: "Secondary", working_directory: @home, default: true)
    assert_not duplicate.valid?
    assert_includes duplicate.errors[:default], "is already set on another project"
  end

  test "User#default_project returns the user's default" do
    users(:admin).projects.destroy_all
    Current.user = users(:admin)
    primary = Project.create!(name: "Primary", working_directory: @home, default: true)
    Project.create!(name: "Side", working_directory: @home)
    assert_equal primary, users(:admin).reload.default_project
  end
end
