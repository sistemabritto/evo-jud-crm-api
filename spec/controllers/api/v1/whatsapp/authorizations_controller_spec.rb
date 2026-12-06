# frozen_string_literal: true

require 'rails_helper'

# Embedded Signup v4 coexistence (FINISH_WHATSAPP_BUSINESS_APP_ONBOARDING) can
# arrive with only waba_id. The exchange must still work, pick the number the
# session reported, and never log the access token.
RSpec.describe Api::V1::Whatsapp::AuthorizationsController, type: :controller do
  let(:controller_instance) { described_class.new }
  let(:business_data) { { 'name' => 'Loja Teste', 'owner_business_info' => { 'id' => 'biz-777' } } }
  let(:phones_data) do
    [
      { 'id' => 'pn-1', 'display_phone_number' => '+55 11 90000-0001' },
      { 'id' => 'pn-2', 'display_phone_number' => '+55 11 90000-0002' }
    ]
  end

  def use_params(hash)
    controller_instance.params = ActionController::Parameters.new(hash)
  end

  describe '#valid_params?' do
    it 'accepts code and waba_id without business_account_id' do
      use_params(code: 'c', waba_id: 'w')
      expect(controller_instance.send(:valid_params?)).to be(true)
    end

    it 'still requires waba_id' do
      use_params(code: 'c', business_account_id: 'b')
      expect(controller_instance.send(:valid_params?)).to be(false)
    end
  end

  describe '#build_response_data' do
    it 'falls back to the WABA owner business when business_account_id is missing' do
      use_params(code: 'c', waba_id: 'w')
      data = controller_instance.send(:build_response_data, 'tok', business_data, phones_data.first(1))

      expect(data[:business_account_id]).to eq('biz-777')
      expect(data[:phone_number_id]).to eq('pn-1')
    end

    it 'refuses to guess when the WABA has several numbers and the session sent none' do
      use_params(code: 'c', waba_id: 'w')

      expect { controller_instance.send(:build_response_data, 'tok', business_data, phones_data) }
        .to raise_error(described_class::PhoneSelectionError)
    end

    it 'keeps the business_account_id sent by the client' do
      use_params(code: 'c', waba_id: 'w', business_account_id: 'biz-client', phone_number_id: 'pn-1')
      data = controller_instance.send(:build_response_data, 'tok', business_data, phones_data)

      expect(data[:business_account_id]).to eq('biz-client')
    end

    it 'picks the phone number reported by the signup session' do
      use_params(code: 'c', waba_id: 'w', phone_number_id: 'pn-2')
      data = controller_instance.send(:build_response_data, 'tok', business_data, phones_data)

      expect(data[:phone_number_id]).to eq('pn-2')
      expect(data[:phone_number]).to eq('+55 11 90000-0002')
    end

    it 'refuses a reported number that is not in the WABA' do
      use_params(code: 'c', waba_id: 'w', phone_number_id: 'pn-x')

      expect { controller_instance.send(:build_response_data, 'tok', business_data, phones_data) }
        .to raise_error(described_class::PhoneSelectionError)
    end
  end

  describe '#log_token_response' do
    it 'does not log the body of a successful token exchange' do
      response = instance_double(HTTParty::Response, code: 200, success?: true, body: '{"access_token":"SECRET"}')
      allow(Rails.logger).to receive(:info)
      allow(Rails.logger).to receive(:error)

      controller_instance.send(:log_token_response, response)

      expect(Rails.logger).not_to have_received(:info).with(/SECRET/)
      expect(Rails.logger).not_to have_received(:error)
    end
  end

  describe 'Graph API calls' do
    it 'sends the token in the Authorization header, not in the URL, and asks for every number' do
      use_params(code: 'c', waba_id: '123')
      allow(HTTParty).to receive(:get)

      controller_instance.send(:fetch_phone_numbers_data, 'tok')

      expect(HTTParty).to have_received(:get).with(
        a_string_ending_with('/123/phone_numbers'),
        hash_including(query: hash_including(limit: 100), headers: { 'Authorization' => 'Bearer tok' })
      )
      expect(HTTParty).not_to have_received(:get).with(anything, hash_including(query: hash_including(:access_token)))
    end
  end
end
