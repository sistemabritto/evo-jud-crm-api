class Api::V1::Whatsapp::AuthorizationsController < Api::V1::BaseController
  require_permissions({
    index: 'whatsapp_authorizations.read',
    show: 'whatsapp_authorizations.read',
    create: 'whatsapp_authorizations.create',
    update: 'whatsapp_authorizations.update',
    destroy: 'whatsapp_authorizations.delete'
  })
  respond_to :json
  include HTTParty
  

  def create
    Rails.logger.info "WhatsApp authorization called for WABA #{waba_id.inspect}"

    return render_missing_params_error unless valid_params?

    begin
      access_token = exchange_authorization_code
      business_data, phones_data = fetch_business_and_phone_data(access_token)
      response_data = build_response_data(access_token, business_data, phones_data)

      Rails.logger.info "WhatsApp authorization ok for WABA #{waba_id} (phone_number_id #{response_data[:phone_number_id]})"
      success_response(data: response_data, message: 'WhatsApp authorization completed successfully')
    rescue PhoneSelectionError => e
      Rails.logger.warn "WhatsApp authorization: #{e.message}"
      error_response(ApiErrorCodes::VALIDATION_ERROR, e.message, status: :unprocessable_entity)
    rescue StandardError => e
      handle_authorization_error(e)
    end
  end

  # The signup session and the WABA must agree on the number; guessing would
  # bind the inbox (and the one-shot coexistence sync) to the wrong number.
  class PhoneSelectionError < StandardError; end

  private

  def valid_params?
    required_params.all?(&:present?)
  end

  # Embedded Signup v4 coexistence (FINISH_WHATSAPP_BUSINESS_APP_ONBOARDING)
  # may send only waba_id, so business_account_id is optional and falls back
  # to the WABA's owner_business_info.
  def required_params
    [authorization_code, waba_id]
  end

  def requested_phone_number_id
    @requested_phone_number_id ||= params[:phone_number_id].presence
  end

  def authorization_code
    @authorization_code ||= params[:code]
  end

  def business_account_id
    @business_account_id ||= params[:business_account_id]
  end

  def waba_id
    @waba_id ||= params[:waba_id]
  end

  def render_missing_params_error
    log_missing_params
    error_response(ApiErrorCodes::MISSING_REQUIRED_FIELD, 'Missing required parameters', status: :bad_request)
  end

  def log_missing_params
    Rails.logger.error 'Missing required parameters: ' \
                       "code=#{authorization_code.present?}, " \
                       "business_account_id=#{business_account_id.present?}, " \
                       "waba_id=#{waba_id.present?}"
  end

  def exchange_authorization_code
    Rails.logger.info 'Making Facebook API call to exchange code for access token...'

    response = HTTParty.post(token_exchange_url, token_exchange_request_options)
    log_token_response(response)

    raise StandardError, "Failed to exchange code: #{response.body}" unless response.success?

    response.parsed_response['access_token']
  end

  def token_exchange_url
    "https://graph.facebook.com/#{api_version}/oauth/access_token"
  end

  def token_exchange_request_options
    {
      body: token_exchange_body.to_json,
      headers: { 'Content-Type' => 'application/json' }
    }
  end

  def token_exchange_body
    {
      client_id: app_id,
      client_secret: app_secret,
      code: authorization_code,
      grant_type: 'authorization_code'
    }
  end

  def log_token_response(response)
    # Never log the body: on success it carries the access token.
    Rails.logger.info "Facebook token response status: #{response.code}"
    Rails.logger.error "Facebook token exchange failed: #{response.body}" unless response.success?
  end

  def fetch_business_and_phone_data(access_token)
    business_data = fetch_business_data(access_token)
    phones_data = fetch_phone_numbers_data(access_token)

    validate_api_responses(business_data, phones_data)

    [business_data.parsed_response, phones_data.parsed_response['data']]
  end

  def fetch_business_data(access_token)
    Rails.logger.info "Fetching business account details for ID: #{waba_id}"

    HTTParty.get(
      "https://graph.facebook.com/#{api_version}/#{waba_id}",
      query: { fields: 'id,name,currency,owner_business_info' },
      headers: { 'Authorization' => "Bearer #{access_token}" }
    )
  end

  def fetch_phone_numbers_data(access_token)
    Rails.logger.info "Fetching phone numbers for business account: #{waba_id}"

    HTTParty.get(
      "https://graph.facebook.com/#{api_version}/#{waba_id}/phone_numbers",
      query: { fields: phone_number_fields, limit: 100 },
      headers: { 'Authorization' => "Bearer #{access_token}" }
    )
  end

  def phone_number_fields
    'id,cc,country_dial_code,display_phone_number,verified_name,' \
      'status,quality_rating,search_visibility,platform_type,code_verification_status'
  end

  def validate_api_responses(business_response, phones_response)
    return if business_response.success? && phones_response.success?

    log_api_response_errors(business_response, phones_response)
    raise StandardError, 'Failed to fetch business account details'
  end

  def log_api_response_errors(business_response, phones_response)
    Rails.logger.error 'Failed to fetch business details or phone numbers'
    Rails.logger.error "Business response: #{business_response.code} - #{business_response.body}"
    Rails.logger.error "Phones response: #{phones_response.code} - #{phones_response.body}"
  end

  def build_response_data(access_token, business_data, phones_data)
    phone = select_phone(phones_data)

    {
      access_token: access_token,
      business_account_id: business_account_id.presence || business_data.dig('owner_business_info', 'id').to_s,
      waba_id: waba_id,
      inbox_name: business_data['name'] || 'WhatsApp Business',
      phone_number: phone ? phone['display_phone_number'] : '',
      phone_number_id: phone ? phone['id'] : ''
    }
  end

  # Use the number the signup session reported. Without it, accept only a
  # WABA with a single number.
  def select_phone(phones_data)
    phones = Array(phones_data)
    raise PhoneSelectionError, 'A conta do WhatsApp não tem número' if phones.empty?

    if requested_phone_number_id.present?
      phone = phones.find { |item| item['id'].to_s == requested_phone_number_id.to_s }
      raise PhoneSelectionError, 'O número escolhido na Meta não pertence a esta conta do WhatsApp' unless phone

      return phone
    end
    return phones.first if phones.one?

    raise PhoneSelectionError, 'A conta do WhatsApp tem mais de um número; conecte de novo escolhendo o número'
  end

  def handle_authorization_error(error)
    Rails.logger.error "Exception in WhatsApp authorization: #{error.class} - #{error.message}"
    Rails.logger.error error.backtrace.join("\n")
    error_response(ApiErrorCodes::INTERNAL_ERROR, 'Internal server error', status: :internal_server_error)
  end

  def api_version
    @api_version ||= GlobalConfigService.load('WP_API_VERSION', 'v23.0')
  end

  def app_id
    @app_id ||= GlobalConfigService.load('WP_APP_ID', '')
  end

  def app_secret
    @app_secret ||= GlobalConfigService.load('WP_APP_SECRET', '')
  end

end
