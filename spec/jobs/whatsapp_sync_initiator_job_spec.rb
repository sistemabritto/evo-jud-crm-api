# frozen_string_literal: true

require 'rails_helper'

# Coexistence channels created from the inbox form store the Meta token only as
# api_key and the business portfolio in business_account_id. The sync calls must
# use that token, subscribe the WABA (not the portfolio) and skip registration.
RSpec.describe WhatsappSyncInitiatorJob do
  let(:job) { described_class.new }
  let(:ok) { instance_double(HTTParty::Response, success?: true, body: '{}') }
  let(:provider_config) do
    {
      'api_key' => 'form-token',
      'phone_number_id' => 'pn-1',
      'business_account_id' => 'biz-777',
      'waba_id' => 'waba-1',
      'is_business_app_onboarding' => true,
      'enable_sync_features' => true,
      'setup_actions' => { 'enable_sync_features' => true, 'register_phone_number' => false }
    }
  end
  let(:channel) do
    Struct.new(:provider_config, :phone_number) do
      def subscribe = true
    end.new(provider_config, '+5511900000001')
  end

  before { allow(HTTParty).to receive(:post).and_return(ok) }

  it 'subscribes through the channel, syncs contacts and history with the api_key, and never registers' do
    allow(channel).to receive(:subscribe).and_call_original

    job.send(:handle_whatsapp_cloud_sync, channel)

    expect(channel).to have_received(:subscribe)
    expect(HTTParty).not_to have_received(:post).with(%r{/register}, anything)
    expect(HTTParty).not_to have_received(:post).with(%r{/subscribed_apps}, anything)
    %w[smb_app_state_sync history].each do |sync_type|
      expect(HTTParty).to have_received(:post)
        .with('https://graph.facebook.com/v23.0/pn-1/smb_app_data',
              hash_including(headers: hash_including('Authorization' => 'Bearer form-token'),
                             body: include(sync_type)))
    end
  end

  it 'prefers access_token when the channel has one' do
    provider_config['access_token'] = 'signup-token'

    expect(job.send(:meta_access_token, channel)).to eq('signup-token')
  end

  it 'registers a non-coexistence number with the token, not the business id' do
    provider_config['is_business_app_onboarding'] = false
    provider_config['setup_actions'] = {}

    job.send(:register_phone_number, channel)

    expect(HTTParty).to have_received(:post)
      .with('https://graph.facebook.com/v23.0/pn-1/register',
            hash_including(headers: hash_including('Authorization' => 'Bearer form-token')))
  end
end
