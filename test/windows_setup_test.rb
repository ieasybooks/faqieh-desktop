require "minitest/autorun"
require "tmpdir"
require_relative "../packaging/shell"

# Run the code emitted for Spinel, replacing the dialog and filesystem calls.
# The hosted Windows installer tests use silent Setup, which cannot consent.
class WindowsSetupTest < Minitest::Test
  HOME = "C:\\Users\\Test User\\AppData\\Local\\Programs\\Faqieh"
  STAGE = "#{HOME}.setup-#{Process.pid}"
  BACKUP = "#{HOME}.backup-#{Process.pid}"

  def setup
    Dir.mktmpdir do |dir|
      shell = File.join(Gem.loaded_specs.fetch("werb").full_gem_path, "shell")
      FileUtils.cp(File.join(shell, "setup_windows.rb"), dir)
      FileUtils.cp(File.join(shell, "shell.rb"), dir)
      Shell.windows_setup(dir)
      code = File.read(File.join(dir, "setup_windows.rb"))
      @switch = code[/^previous = .*?^    shortcuts_for\(name\).*?$/m] or flunk "Missing generated installation switch"
    end
  end

  def install(accept: true, open: false, failed: [], attributes: 0x10)
    moves, removed, messages, shortcuts = [], [], [], []
    @moves, @removed, @messages, @shortcuts = moves, removed, messages, shortcuts
    setup = Module.new
    %i[Setup WinSetup Desktop].each { |name| setup.const_set(name, setup) }
    setup.define_singleton_method(:wide) { |value| value }
    setup.define_singleton_method(:GetFileAttributesW) { |_| attributes }
    setup.define_singleton_method(:check_installation) { |*| 9 }
    setup.define_singleton_method(:OpenMutexW) { |*| open ? 1 : nil }
    setup.define_singleton_method(:CloseHandle) { |_| }
    setup.define_singleton_method(:MoveFileW) { |from, to| moves << [from, to]; !failed.include?(from) }
    setup.define_singleton_method(:remove_setup_folder) { |path| removed << path }
    setup.define_singleton_method(:ask) { |_, question| messages << question; accept }
    setup.define_singleton_method(:alert) { |_, message| messages << message }
    setup.define_singleton_method(:shortcuts_for) { |_| %w[desktop start] }
    setup.define_singleton_method(:make_shortcut) { |*fields| shortcuts << fields }
    setup.module_eval(<<~CODE)
      def self.run(destination, home)
        name = "Faqieh"
        silent = false
        files = ["Faqieh.exe|0|1", "icon.ico|1|2"]
        #{@switch}
      end
    CODE
    setup.run(HOME, STAGE)
    0
  rescue SystemExit => error
    error.status
  end

  def test_fresh_install_accepts_both_representations_of_invalid_attributes
    [-1, 0xffff_ffff].each do |attributes|
      assert_equal 0, install(attributes:)
      assert_equal [[STAGE, HOME]], @moves
      assert_empty @messages
    end
  end

  def test_repair_needs_consent_and_a_closed_window_even_for_a_link
    assert_equal 9, install(accept: false)
    assert_includes @messages.first, BACKUP
    assert_empty @moves
    assert_equal [STAGE], @removed
    assert_equal 1, install(open: true)
    assert_includes @messages.last, "Close Faqieh"
    assert_empty @moves
    assert_equal [STAGE], @removed
  end

  def test_confirmed_repair_keeps_the_backup_and_points_shortcuts_at_the_new_app
    assert_equal 0, install
    assert_equal [[HOME, BACKUP], [STAGE, HOME]], @moves
    assert_empty @removed
    expected = %w[desktop start].map { |link| [link, "#{HOME}\\Faqieh.exe", HOME, "#{HOME}\\icon.ico"] }
    assert_equal expected, @shortcuts
  end

  def test_failed_replacement_restores_the_original_or_identifies_the_kept_backup
    assert_equal 1, install(failed: [STAGE])
    assert_equal [[HOME, BACKUP], [STAGE, HOME], [BACKUP, HOME]], @moves
    assert_equal [STAGE], @removed
    assert_empty @shortcuts
    assert_equal 1, install(failed: [STAGE, BACKUP])
    assert_includes @messages.last, BACKUP
    assert_equal [STAGE], @removed
    assert_empty @shortcuts
  end
end
