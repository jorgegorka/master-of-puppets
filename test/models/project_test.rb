require "test_helper"

class ProjectTest < ActiveSupport::TestCase
  setup { Current.user = users(:one) }

  test "valid with name + slug + absolute existing working_directory" do
    p = Project.new(name: "Demo", working_directory: Rails.root.to_s)
    assert_predicate p, :valid?, p.errors.full_messages.inspect
  end

  test "derives slug from name" do
    p = Project.new(name: "Some Repo Name!", working_directory: Rails.root.to_s)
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

  test "slug must be unique per user" do
    Project.create!(name: "Alpha", working_directory: Rails.root.to_s)
    dup = Project.new(name: "Alpha", working_directory: Rails.root.to_s)
    assert_not dup.valid?
    assert_includes dup.errors[:slug], "has already been taken"
  end

  test "two users can share a slug" do
    Project.create!(name: "Foo", working_directory: Rails.root.to_s)
    Current.user = users(:two)
    p2 = Project.create!(name: "Foo", working_directory: Rails.root.to_s)
    assert_predicate p2, :persisted?
  end

  test "only one default project per user" do
    # users(:admin) has only the fixture default and no runtime children,
    # so we can drop it cleanly and re-create from scratch in this test.
    users(:admin).projects.destroy_all
    Current.user = users(:admin)
    Project.create!(name: "Primary", working_directory: Rails.root.to_s, default: true)
    duplicate = Project.new(name: "Secondary", working_directory: Rails.root.to_s, default: true)
    assert_not duplicate.valid?
    assert_includes duplicate.errors[:default], "is already set on another project"
  end

  test "User#default_project returns the user's default" do
    users(:admin).projects.destroy_all
    Current.user = users(:admin)
    primary = Project.create!(name: "Primary", working_directory: Rails.root.to_s, default: true)
    Project.create!(name: "Side", working_directory: Rails.root.to_s)
    assert_equal primary, users(:admin).reload.default_project
  end
end
