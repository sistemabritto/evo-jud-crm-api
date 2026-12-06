# frozen_string_literal: true

class Public::Api::V1::CalBookingsController < PublicController
  def create
    return head :service_unavailable unless File.readable?('/run/secrets/cal_crm_booking_key')
    return head :payload_too_large if request.content_length.to_i > 65_536

    body = request.raw_post
    return head :payload_too_large if body.bytesize > 65_536

    key = File.read('/run/secrets/cal_crm_booking_key').strip
    signature = request.headers['X-Cal-Signature-256'].to_s
    expected = OpenSSL::HMAC.hexdigest('SHA256', key, body)
    return head :unauthorized unless key.present? && ActiveSupport::SecurityUtils.secure_compare(signature, expected)

    event = JSON.parse(body)
    return head :unprocessable_entity unless event.is_a?(Hash)

    Public::CalBookingSync.new(event).perform
    head :no_content
  rescue JSON::ParserError, Public::CalBookingSync::InvalidEvent
    head :unprocessable_entity
  rescue ActiveRecord::ActiveRecordError, Public::CalBookingSync::WriteFailure => e
    Rails.logger.error("Cal.com booking sync failed (#{e.class})")
    head :service_unavailable
  end
end
