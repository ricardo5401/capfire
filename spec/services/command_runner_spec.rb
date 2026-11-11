# frozen_string_literal: true

require 'rails_helper'

RSpec.describe CommandRunner do
  around do |example|
    Dir.mktmpdir do |dir|
      @dir = File.realpath(dir)
      example.run
    end
  end

  def run(command_string)
    app_config = instance_double(AppConfig, work_dir: @dir)
    lines = []
    exit_code = described_class.new(app: 'demo', env: 'production', app_config: app_config,
                                    command_string: command_string).run { |line| lines << line }
    [ exit_code, lines ]
  end

  it 'runs the command inside the app work_dir and returns its exit code' do
    exit_code, lines = run('pwd; exit 3')

    expect(exit_code).to eq(3)
    expect(lines.last).to eq(@dir)
  end

  # Capfire's own Ruby (RVM/rbenv/asdf) must not leak into the child, or the
  # app ignores its `.ruby-version` and Bundler aborts with
  # "Your Ruby version is X, but your Gemfile specified Y".
  it "does not leak Capfire's Ruby version-manager env into the child" do
    leaked = {
      'GEM_HOME' => '/rvm/gems/ruby-3.3.13', 'MY_RUBY_HOME' => '/rvm/rubies/ruby-3.3.13',
      'RUBY_VERSION' => 'ruby-3.3.13', 'rvm_ruby_string' => 'ruby-3.3.13', 'RBENV_VERSION' => '3.3.13'
    }
    original = ENV.to_h.slice(*leaked.keys)
    ENV.update(leaked)
    # with_unbundled_env restores Bundler's boot-time ENV snapshot, which
    # would drop the vars set above; yield straight through instead.
    allow(Bundler).to receive(:with_unbundled_env).and_yield

    _, lines = run('echo "[$GEM_HOME|$MY_RUBY_HOME|$RUBY_VERSION|$rvm_ruby_string|$RBENV_VERSION]"')

    expect(lines.last).to eq('[||||]')
  ensure
    leaked.each_key { |key| ENV[key] = original[key] }
  end
end
