# frozen_string_literal: true

require 'rails_helper'

# Coexistence channels created from the inbox form store the Meta token only as
# api_key. The one-shot smb_app_data syncs must use that token, run only after
# the WABA subscription is confirmed, and never be requested twice.
RSpec.describe WhatsappSyncInitiatorJob do
  let(:job) { described_class.new }
  let(:ok) { instance_double(HTTParty::Response, success?: true, code: 200, body: '{}') }
  let(:provider_config) do
    {
      'api_key' => 'form-token',
      'phone_number_id' => 'pn-1',
      'business_account_id' => 'biz-777',
      'waba_id' => '1234567890',
      'is_business_app_onboarding' => true,
      'enable_sync_features' => true,
      'setup_actions' => { 'enable_sync_features' => true, 'register_phone_number' => false }
    }
  end
  let(:channel_class) do
    Struct.new(:provider_config, :phone_number, :subscribed) do
      def subscribe = subscribed

      def update_columns(attrs)
        self.provider_config = attrs[:provider_config]
      end
    end
  end
  let(:channel) { channel_class.new(provider_config, '+5511900000001', true) }
  let(:smb_url) { 'https://graph.facebook.com/v23.0/pn-1/smb_app_data' }

  before do
    allow(HTTParty).to receive(:post).and_return(ok)
    allow(MetaBaseUrl).to receive(:enabled?).and_return(false)
  end

  it 'subscribes through the channel, syncs contacts and history with the api_key, and never registers' do
    job.send(:handle_whatsapp_cloud_sync, channel)

    expect(HTTParty).not_to have_received(:post).with(%r{/register}, anything)
    %w[smb_app_state_sync history].each do |sync_type|
      expect(HTTParty).to have_received(:post)
        .with(smb_url, hash_including(headers: hash_including('Authorization' => 'Bearer form-token'),
                                      body: include(sync_type)))
    end
    expect(channel.provider_config['smb_sync_requested'].keys).to contain_exactly('smb_app_state_sync', 'history')
  end

  it 'does not spend the one-shot sync when the webhook subscription failed' do
    channel.subscribed = false

    expect { job.send(:handle_whatsapp_cloud_sync, channel) }
      .to raise_error(described_class::SubscriptionError)
    expect(HTTParty).not_to have_received(:post).with(smb_url, anything)
  end

  it 'does not ask Meta again for a sync it already accepted' do
    provider_config['smb_sync_requested'] = { 'smb_app_state_sync' => '2026-11-29T20:00:00Z' }

    job.send(:handle_whatsapp_cloud_sync, channel)

    expect(HTTParty).to have_received(:post).with(smb_url, anything).once
    expect(HTTParty).to have_received(:post).with(smb_url, hash_including(body: include('history')))
  end

  it 'does not mark a sync that Meta refused' do
    refused = instance_double(HTTParty::Response, success?: false, code: 400, body: '{"error":{}}')
    allow(HTTParty).to receive(:post).with(smb_url, anything).and_return(refused)

    job.send(:handle_whatsapp_cloud_sync, channel)

    expect(channel.provider_config['smb_sync_requested']).to be_nil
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
