require File.expand_path(__FILE__).sub(%r(/test/.*), '/test/test_helper.rb')
require File.expand_path(__FILE__).sub(%r(/test/.*), '/lib/scout/llm/agent/path.rb')

require "tmpdir"

# Canonical virtual-path form (extension alias rule) for the generic Path
# engine: on a kind that declares an ordinary physical extension, a virtual
# path carrying ONE copy of that extension addresses the SAME canonical
# resource (same receipt/doc_id identity, same physical file), while a
# DOUBLED extension is rejected with a concise correction and no mutation.
# The rule lives at the shared resolution/inverse-mapping boundary
# (path_canonical + path_list emission) and is applied uniformly by every
# consuming operation.  See doc/developer/PathEngine.md, "Canonical path
# form".
class TestPathCanonicalForm < Test::Unit::TestCase
  def setup
    @tmpdir = Scout.tmp.agent_path_test_canonical.find
    FileUtils.mkdir_p(@tmpdir)
    @agent = LLM.agent
  end

  def teardown
    FileUtils.remove_entry(@tmpdir) if @tmpdir && File.exist?(@tmpdir)
  end

  # An ordinary .rb kind with the full generic operation surface, mirroring
  # the v3 evidence (AGSStratum/vehicle_call_partition.rb.rb).
  def register_ruby_kind(name = "rbkind")
    @agent.register_path_kind(
      name,
      "description" => "Ruby sources",
      "locations" => %w[tmp project],
      "default_location" => "tmp",
      "roots" => {
        "tmp" => File.join(@tmpdir, name, "tmp"),
        "project" => File.join(@tmpdir, name, "project")
      },
      "extension" => "rb",
      "capabilities" => {
        "read" => true, "write" => true, "edit" => true, "list" => true,
        "move" => true, "rename" => true, "delete" => true,
        "validate" => true, "smoke" => true, "promote" => true, "patch" => true
      },
      "validate" => ->(_agent, _path, _location, _args) { "valid" },
      "promotion_destination" => "project"
    )
  end

  def register_extension_kind(name, extension)
    @agent.register_path_kind(
      name,
      "description" => "#{name} kind",
      "locations" => ["project"],
      "default_location" => "project",
      "roots" => {"project" => File.join(@tmpdir, name)},
      "extension" => extension,
      "capabilities" => {"read" => true, "write" => true, "list" => true}
    )
  end

  # ------------------------------------------------------------------
  # Criterion 1: suffixless and single-suffixed spellings address the
  # same resource and the same receipt identity; exactly one file.
  # ------------------------------------------------------------------

  def test_single_extension_alias_addresses_same_resource_and_receipt
    register_ruby_kind
    root = File.join(@tmpdir, "rbkind", "tmp")

    # Writing the SINGLE-SUFFIXED form creates the canonical physical file
    # (v3 scenario 06: this used to create vehicle_call_partition.rb.rb).
    result = @agent.path_write(
      "kind" => "rbkind", "path" => "sign_profile.rb", "content" => "first\n"
    )
    assert_equal "sign_profile", result["path"]
    assert_equal "rbkind::sign_profile", result["doc_id"]
    assert_equal File.join(root, "sign_profile.rb"), result["target_file"]

    # Exactly one physical file: no double-suffixed sibling.
    assert_equal ["sign_profile.rb"], Dir.children(root).sort

    # Writing the CANONICAL form updates the SAME file, same identity.
    canonical = @agent.path_write(
      "kind" => "rbkind", "path" => "sign_profile", "content" => "second\n"
    )
    assert_equal "rbkind::sign_profile", canonical["doc_id"]
    assert_equal ["sign_profile.rb"], Dir.children(root).sort
    assert_equal "second\n", File.read(File.join(root, "sign_profile.rb"))

    # Reading through either spelling yields the same content and the same
    # receipt identity.
    bare = @agent.path_read("kind" => "rbkind", "path" => "sign_profile")
    suffixed = @agent.path_read("kind" => "rbkind", "path" => "sign_profile.rb")
    assert_equal "second\n", bare["content"]
    assert_equal "second\n", suffixed["content"]
    assert_equal bare["doc_id"], suffixed["doc_id"]
    assert_equal "sign_profile", suffixed["path"]
  end

  def test_dotted_names_not_matching_the_extension_are_untouched
    register_ruby_kind
    root = File.join(@tmpdir, "rbkind", "tmp")

    # Only the DECLARED extension is ever considered: other dots survive.
    @agent.path_write(
      "kind" => "rbkind", "path" => "data.environments", "content" => "cfg\n"
    )
    assert File.file?(File.join(root, "data.environments.rb"))

    # A dotted base with the declared suffix keeps its base verbatim.
    @agent.path_write(
      "kind" => "rbkind", "path" => "v1.2.rb", "content" => "v\n"
    )
    assert File.file?(File.join(root, "v1.2.rb"))
    assert_equal "v1.2", @agent.path_read("kind" => "rbkind", "path" => "v1.2.rb")["path"]
  end

  # ------------------------------------------------------------------
  # Criterion 2: doubled extension rejected, concise correction, no
  # mutation.
  # ------------------------------------------------------------------

  def test_double_extension_is_rejected_with_correction_and_no_mutation
    register_ruby_kind
    root = File.join(@tmpdir, "rbkind", "tmp")
    FileUtils.mkdir_p(root)

    error = assert_raise(ParameterException) do
      @agent.path_write(
        "kind" => "rbkind", "path" => "vehicle_call_partition.rb.rb", "content" => "x"
      )
    end
    assert_match(/repeats the \.rb extension/, error.message)
    assert_match(/vehicle_call_partition/, error.message)
    assert_match(/"vehicle_call_partition"/, error.message)

    # No file created, no partial mutation.
    assert_equal [], Dir.children(root)

    # The same rejection holds for every identity-dependent operation.
    operations = {
      "read" => -> { @agent.path_read("kind" => "rbkind", "path" => "a.rb.rb") },
      "edit" => -> { @agent.path_edit("kind" => "rbkind", "path" => "a.rb.rb",
                                      "selector" => {"type" => "lines", "start" => 1, "end" => 1},
                                      "replacement" => "x") },
      "delete" => -> { @agent.path_delete("kind" => "rbkind", "path" => "a.rb.rb") },
      "move_source" => -> { @agent.path_move("kind" => "rbkind", "path" => "a.rb.rb",
                                             "destination" => "b") },
      "move_destination" => -> { @agent.path_move("kind" => "rbkind", "path" => "a",
                                                  "destination" => "b.rb.rb") },
      "rename_name" => -> { @agent.path_rename("kind" => "rbkind", "path" => "a",
                                               "name" => "b.rb.rb") },
      "validate" => -> { @agent.path_validate("kind" => "rbkind", "path" => "a.rb.rb") },
      "list_prefix" => -> { @agent.path_list("kind" => "rbkind", "path" => "sub.rb.rb") }
    }
    operations.each do |label, call|
      begin
        call.call
        flunk "#{label}: doubled extension was not rejected"
      rescue ParameterException => e
        unless e.message =~ /repeats the \.rb extension/
          flunk "#{label}: unexpected rejection message: #{e.message}"
        end
      end
    end
    assert_equal [], Dir.children(root)

    # Even a tripled suffix is rejected, not partially stripped.
    assert_raise(ParameterException) do
      @agent.path_write("kind" => "rbkind", "path" => "a.rb.rb.rb", "content" => "x")
    end
    assert_equal [], Dir.children(root)
  end

  # ------------------------------------------------------------------
  # Criterion 3: read/list/validate/run/move/rename round-trip through
  # the same canonical identity; listings emit canonical names only.
  # ------------------------------------------------------------------

  def test_read_list_validate_move_and_rename_round_trip_through_canonical_identity
    register_ruby_kind
    root = File.join(@tmpdir, "rbkind", "tmp")

    @agent.path_write("kind" => "rbkind", "path" => "origin.rb", "content" => "moved\n")
    FileUtils.mkdir_p(File.join(root, "sub"))
    @agent.path_write("kind" => "rbkind", "path" => "sub/nested.rb", "content" => "nested\n")

    # path_list emits canonical names only (inverse mapping).
    assert_equal ["origin", "sub/nested"],
                 @agent.path_list("kind" => "rbkind")

    # A suffixed LIST PREFIX addresses the same subtree as the canonical
    # prefix (previously it resolved a bogus file-shaped target).
    assert_equal ["sub/nested"], @agent.path_list("kind" => "rbkind", "path" => "sub.rb")

    # Kind hook (validate) receives the canonical virtual path.
    seen = []
    @agent.register_path_kind(
      "hookkind",
      "description" => "hook kind", "locations" => ["project"],
      "default_location" => "project",
      "roots" => {"project" => File.join(@tmpdir, "hookkind")},
      "extension" => "rb",
      "capabilities" => {"read" => true, "write" => true, "validate" => true},
      "validate" => ->(_agent, path, _location, _args) { seen << path; "valid" }
    )
    @agent.path_write("kind" => "hookkind", "path" => "draft.rb", "content" => "x\n")
    result = @agent.path_validate("kind" => "hookkind", "path" => "draft.rb")
    assert_equal "valid", result
    assert_equal ["draft"], seen

    # Custom :full operation (a probe-run analogue) receives the canonical
    # path and its target is the canonical physical file.
    dispatched = []
    @agent.register_path_kind(
      "runkind",
      "description" => "run kind", "locations" => ["project"],
      "default_location" => "project",
      "roots" => {"project" => File.join(@tmpdir, "runkind")},
      "extension" => "rb",
      "capabilities" => {"read" => true, "write" => true},
      "operations" => {
        "run" => {
          "description" => "Run a resource.",
          "implementation" => ->(agent, target, args) {
            dispatched << [target.to_s, args["path"]]
            {"ran" => target.to_s}
          },
          "authorization" => :read,
          "type" => :full
        }
      }
    )
    @agent.path_write("kind" => "runkind", "path" => "probe.rb", "content" => "x\n")
    run = @agent.path_dispatch(kind: "runkind", operation: "run", "path" => "probe.rb")
    assert_equal File.join(@tmpdir, "runkind", "probe.rb"), run["ran"]
    assert_equal [File.join(@tmpdir, "runkind", "probe.rb"), "probe"], dispatched.first

    # Move: BOTH endpoints funnel through the canonical identity.
    move = @agent.path_move("kind" => "rbkind", "path" => "origin.rb",
                            "destination" => "renamed.rb")
    assert_equal "origin", move["path"]
    assert_equal "renamed", move["destination"]
    assert File.file?(File.join(root, "renamed.rb"))
    assert_false File.exist?(File.join(root, "origin.rb"))
    # The moved resource is addressable through both spellings.
    assert_equal "moved\n",
                 @agent.path_read("kind" => "rbkind", "path" => "renamed.rb")["content"]

    rename = @agent.path_rename("kind" => "rbkind", "path" => "renamed.rb", "name" => "final")
    assert_equal "renamed", rename["path"]
    assert_equal "final", rename["name"]
    assert File.file?(File.join(root, "final.rb"))
  end

  # ------------------------------------------------------------------
  # Criterion 4: legacy double-suffixed artifacts are never selected,
  # overwritten or removed by a canonical request; diagnostic when both
  # exist; recovery through an authorized physical-file operation.
  # ------------------------------------------------------------------

  def test_legacy_double_suffixed_artifact_is_diagnosed_and_untouched
    register_ruby_kind
    root = File.join(@tmpdir, "rbkind", "tmp")
    FileUtils.mkdir_p(root)

    # A malformed legacy artifact alongside the canonical file.
    File.write(File.join(root, "legacy.rb.rb"), "legacy malformed content\n")
    File.write(File.join(root, "legacy.rb"), "canonical content\n")

    # A canonical READ returns the canonical file and diagnoses the
    # artifact; it never selects the artifact.
    read = @agent.path_read("kind" => "rbkind", "path" => "legacy")
    assert_equal "canonical content\n", read["content"]
    assert_match(/legacy malformed artifact exists at .*legacy\.rb\.rb/, read["legacy_artifact"])

    # A canonical WRITE updates only the canonical file.
    write = @agent.path_write("kind" => "rbkind", "path" => "legacy.rb",
                              "content" => "updated\n")
    assert_equal "legacy malformed content\n",
                 File.read(File.join(root, "legacy.rb.rb"))
    assert_equal "updated\n", File.read(File.join(root, "legacy.rb"))
    assert_match(/legacy\.rb\.rb/, write["legacy_artifact"])

    # path_list surfaces the artifact VERBATIM (never a misleading
    # canonical name, never silently hidden) and never aliases it.
    listing = @agent.path_list("kind" => "rbkind")
    assert listing.include?("legacy.rb.rb")
    assert listing.include?("legacy")
    assert_false listing.include?("legacy.rb")

    # A canonical DELETE removes only the canonical file; the artifact
    # survives untouched.
    @agent.path_delete("kind" => "rbkind", "path" => "legacy")
    assert_false File.exist?(File.join(root, "legacy.rb"))
    assert_equal "legacy malformed content\n",
                 File.read(File.join(root, "legacy.rb.rb"))

    # The artifact is not addressable through the kind at all.
    assert_raise(ParameterException) do
      @agent.path_read("kind" => "rbkind", "path" => "legacy.rb.rb")
    end

    # DOCUMENTED RECOVERY: an authorized physical-file operation (here the
    # ordinary file tools any agent sandbox exposes) moves the artifact's
    # content into the canonical physical file and removes the artifact.
    # The engine then addresses the recovered resource canonically, with
    # no further diagnostic.
    File.write(File.join(root, "legacy.rb"), "recovered\n")
    File.delete(File.join(root, "legacy.rb.rb"))
    recovered = @agent.path_read("kind" => "rbkind", "path" => "legacy.rb")
    assert_equal "recovered\n", recovered["content"]
    assert_nil recovered["legacy_artifact"]
  end

  # ------------------------------------------------------------------
  # Criterion 5: other extension spellings behave per their declared
  # contracts.
  # ------------------------------------------------------------------

  def test_python_kind_follows_the_same_alias_rule
    register_extension_kind("pykind", "py")
    root = File.join(@tmpdir, "pykind")

    @agent.path_write("kind" => "pykind", "path" => "task.py", "content" => "print()\n")
    assert File.file?(File.join(root, "task.py"))
    assert_equal ["task.py"], Dir.children(root).sort

    assert_equal "print()\n",
                 @agent.path_read("kind" => "pykind", "path" => "task")["content"]
    assert_equal ["task"], @agent.path_list("kind" => "pykind")

    error = assert_raise(ParameterException) do
      @agent.path_write("kind" => "pykind", "path" => "task.py.py", "content" => "x")
    end
    assert_match(/repeats the \.py extension/, error.message)
    assert_equal ["task.py"], Dir.children(root).sort
  end

  def test_compound_extension_kind_uses_the_whole_declared_suffix
    register_extension_kind("tgzkind", "tar.gz")
    root = File.join(@tmpdir, "tgzkind")

    # The whole compound suffix is the declared extension: one copy is an
    # alias, two are rejected.
    @agent.path_write("kind" => "tgzkind", "path" => "archive.tar.gz", "content" => "t\n")
    assert File.file?(File.join(root, "archive.tar.gz"))
    assert_equal ["archive"], @agent.path_list("kind" => "tgzkind")

    error = assert_raise(ParameterException) do
      @agent.path_write("kind" => "tgzkind", "path" => "archive.tar.gz.tar.gz",
                        "content" => "x")
    end
    assert_match(/repeats the \.tar\.gz extension/, error.message)
    assert_equal ["archive.tar.gz"], Dir.children(root).sort
  end

  def test_extensionless_kind_performs_no_aliasing
    @agent.register_path_kind(
      "barekind",
      "description" => "No declared extension",
      "locations" => ["project"],
      "default_location" => "project",
      "roots" => {"project" => File.join(@tmpdir, "barekind")},
      "capabilities" => {"read" => true, "write" => true, "list" => true}
    )
    root = File.join(@tmpdir, "barekind")

    # Without a declared extension there is no alias rule: dotted names
    # are legitimate verbatim virtual names (nothing is stripped, nothing
    # inferred).
    @agent.path_write("kind" => "barekind", "path" => "notes.rb", "content" => "n\n")
    @agent.path_write("kind" => "barekind", "path" => "weird.rb.rb", "content" => "w\n")
    assert File.file?(File.join(root, "notes.rb"))
    assert File.file?(File.join(root, "weird.rb.rb"))
    assert_equal ["notes.rb", "weird.rb.rb"].sort, @agent.path_list("kind" => "barekind").sort

    read = @agent.path_read("kind" => "barekind", "path" => "notes.rb")
    assert_equal "notes.rb", read["path"]
    assert_equal "barekind::notes.rb", read["doc_id"]
  end

  def test_resolver_kind_paths_pass_through_verbatim
    resolved = []
    @agent.register_path_kind(
      "resolver",
      "description" => "Custom resolver owns its mapping",
      "locations" => ["project"],
      "default_location" => "project",
      "roots" => {"project" => File.join(@tmpdir, "resolver")},
      "resolve" => ->(_agent, path, _location) { resolved << path; File.join(@tmpdir, "resolver", path) },
      "capabilities" => {"read" => true, "write" => true}
    )
    root = File.join(@tmpdir, "resolver")
    FileUtils.mkdir_p(File.join(root, "AGSTF"))
    File.write(File.join(root, "AGSTF", "sign_profile.rb"), "res\n")

    # A resolver kind owns its mapping: the engine applies no extension
    # alias rule, and the path reaches the resolver verbatim.
    result = @agent.path_read("kind" => "resolver", "path" => "AGSTF/sign_profile.rb")
    assert_equal "res\n", result["content"]
    assert_equal ["AGSTF/sign_profile.rb"], resolved
  end

  # ------------------------------------------------------------------
  # Criterion 6 (extension-kind half): traversal and symlinked listing
  # prefixes stay contained.  (The general sandbox suites remain the
  # authority for the unchanged containment checks.)
  # ------------------------------------------------------------------

  def test_list_prefix_traversal_and_symlink_stay_contained
    register_extension_kind("rbkind2", "rb")
    root = File.join(@tmpdir, "rbkind2")
    FileUtils.mkdir_p(File.join(root, "inside"))
    File.write(File.join(root, "inside", "a.rb"), "a\n")

    # Traversal out of the kind root is denied for a listing prefix (the
    # prefix names a location under the kind's PARENT, outside the root).
    assert_raise(ParameterException) do
      @agent.path_list("kind" => "rbkind2", "path" => "../outside_subtree")
    end

    # A symlinked directory inside the root that points outside is denied
    # for listing: the enumeration BASE is what gets authorized, not a
    # sibling file target.
    outside = Dir.mktmpdir("canonical-outside")
    FileUtils.mkdir_p(File.join(outside, "secret"))
    File.write(File.join(outside, "secret", "leak.rb"), "leak\n")
    File.symlink(outside, File.join(root, "linked"))

    error = assert_raise(ParameterException) do
      @agent.path_list("kind" => "rbkind2", "path" => "linked")
    end
    assert_match(/Path access denied by sandbox/, error.message)
  ensure
    FileUtils.remove_entry(outside) if outside && File.exist?(outside)
  end

  # ------------------------------------------------------------------
  # Criterion 7: missing required path is a concise, attributable
  # diagnostic, and exported schemas make the requirement clear.
  # ------------------------------------------------------------------

  def test_missing_path_diagnostic_names_the_operation
    register_ruby_kind

    error = assert_raise(ParameterException) do
      @agent.path_read("kind" => "rbkind")
    end
    assert_equal 'Missing required argument "path" for path operation path_read',
                 error.message

    # Custom operation dispatch: the diagnostic names the operation (the
    # v3 scenario-06 shape: a run-like operation invoked without path).
    @agent.register_path_kind(
      "runkind",
      "description" => "run kind", "locations" => ["project"],
      "default_location" => "project",
      "roots" => {"project" => File.join(@tmpdir, "runkind")},
      "extension" => "rb",
      "capabilities" => {"read" => true, "write" => true},
      "operations" => {
        "run" => {
          "description" => "Run a resource.",
          "implementation" => ->(_agent, _target, _args) { {"ran" => true} },
          "authorization" => :read,
          "type" => :full
        }
      }
    )
    error = assert_raise(ParameterException) do
      @agent.path_dispatch(kind: "runkind", operation: "run")
    end
    assert_equal 'Missing required argument "path" for path operation run',
                 error.message
  end

  def test_exported_schemas_make_required_path_visible
    register_ruby_kind

    tools = @agent.other_options[:tools]

    # Built-in operations: kind and path are required and the path
    # property documents the canonical form and its requirement.
    %w[path_read path_write path_edit path_move path_rename
       path_delete path_validate path_promote path_patch].each do |tool|
      definition = tools.fetch(tool).last
      parameters = definition.dig(:function, :parameters)
      assert_includes parameters[:required], "kind", tool
      assert_includes parameters[:required], "path", tool
      assert_match(/Required/, parameters[:properties][:path][:description], tool)
      assert_match(/extension/, parameters[:properties][:path][:description], tool)
    end

    # path_list keeps path optional (root enumeration).
    list_parameters = tools.fetch("path_list").last.dig(:function, :parameters)
    assert_equal ["kind"], list_parameters[:required]
    assert_match(/Optional subdirectory prefix/, list_parameters[:properties][:path][:description])

    # Custom-operation tools inherit the same required kind/path pair and
    # path documentation.
    @agent.register_path_kind(
      "runkind",
      "description" => "run kind", "locations" => ["project"],
      "default_location" => "project",
      "roots" => {"project" => File.join(@tmpdir, "runkind")},
      "extension" => "rb",
      "capabilities" => {"read" => true, "write" => true},
      "operations" => {
        "run" => {
          "description" => "Run a resource.",
          "implementation" => ->(_agent, _target, _args) { {"ran" => true} },
          "authorization" => :read,
          "type" => :full
        }
      }
    )
    definition = @agent.other_options[:tools].fetch("run").last
    parameters = definition.dig(:function, :parameters)
    assert_includes parameters[:required], "kind"
    assert_includes parameters[:required], "path"
    assert_match(/Required/, parameters[:properties][:path][:description])

    # The kind registry entry exposes the declared extension so agents can
    # construct canonical virtual names.
    entry = @agent.path_kinds["rbkind"]
    assert_equal "rb", entry["extension"]
  end

  # ------------------------------------------------------------------
  # Promotion round-trips through the canonical identity as well.
  # ------------------------------------------------------------------

  def test_promotion_uses_canonical_identity_for_both_endpoints
    register_ruby_kind

    @agent.path_write("kind" => "rbkind", "path" => "draft.rb", "content" => "d\n")
    result = @agent.path_promote("kind" => "rbkind", "path" => "draft.rb")

    assert_equal "draft", result["path"]
    assert_equal "draft", result["destination"]["path"]
    assert_equal File.join(@tmpdir, "rbkind", "project", "draft.rb"),
                 result["promotion_target"]
    assert File.file?(File.join(@tmpdir, "rbkind", "project", "draft.rb"))
    assert_false File.exist?(File.join(@tmpdir, "rbkind", "tmp", "draft.rb"))
  end
end
