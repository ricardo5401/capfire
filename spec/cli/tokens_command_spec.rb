# frozen_string_literal: true

require 'rails_helper'
require 'capfire_cli'

RSpec.describe CapfireCli::TokensCommand do
  def cli(*args)
    out = StringIO.new
    $stdout = out
    described_class.start(args)
    out.string
  ensure
    $stdout = STDOUT
  end

  let!(:old_token) do
    ApiToken.create!(jti: 'old-jti', name: 'juan',
                     grants: [ { 'app' => 'myapp', 'envs' => [ 'production' ], 'cmds' => [ 'deploy' ] } ],
                     issued_at: 10.days.ago, expires_at: 20.days.from_now)
  end

  describe 'renew' do
    it 'issues a new token with the same name and grants, and revokes the old one' do
      output = cli('renew', old_token.id.to_s, '--expires-in', '7d')

      new_token = ApiToken.where.not(id: old_token.id).sole
      expect(new_token.name).to eq('juan')
      expect(new_token.grants_list).to eq(old_token.grants_list)
      expect(new_token.expires_at).to be_within(5.seconds).of(7.days.from_now)
      expect(old_token.reload).to be_revoked
      expect(RevokedToken.exists?(jti: 'old-jti')).to be(true)

      jwt = output.lines.last.strip
      expect(JwtService.decode!(jwt)[:jti]).to eq(new_token.jti)
    end

    it 'keeps the original lifetime when --expires-in is omitted' do
      cli('renew', 'old-jti')

      new_token = ApiToken.where.not(id: old_token.id).sole
      expect(new_token.expires_at).to be_within(5.seconds).of(30.days.from_now)
    end

    it 'refuses to renew a revoked token' do
      old_token.revoke!
      expect { cli('renew', old_token.id.to_s) }.to raise_error(SystemExit)
      expect(ApiToken.count).to eq(1)
    end
  end

  describe 'revoke' do
    it 'still revokes by id' do
      expect(cli('revoke', old_token.id.to_s)).to include("revoked token ##{old_token.id}")
      expect(old_token.reload).to be_revoked
    end
  end
end
