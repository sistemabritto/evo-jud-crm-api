# frozen_string_literal: true

class Public::CalBookingSync
  class InvalidEvent < StandardError; end
  class WriteFailure < StandardError; end

  STATUSES = {
    'BOOKING_CREATED' => 'Confirmada',
    'BOOKING_CONFIRMED' => 'Confirmada',
    'BOOKING_RESCHEDULED' => 'Remarcada',
    'BOOKING_CANCELLED' => 'Cancelada'
  }.freeze
  SUMMARY_KEY = 'agendamento_cal'
  META_KEY = 'agendamento_cal_dados'

  def initialize(event)
    @event = event
  end

  def perform
    status = STATUSES[@event['triggerEvent']]
    return unless status

    booking = @event['payload']
    raise InvalidEvent unless booking.is_a?(Hash)

    uid = booking['uid'].to_s
    raise InvalidEvent unless uid.match?(/\A[\w-]{1,128}\z/)

    attendee = Array(booking['attendees']).first
    raise InvalidEvent unless attendee.is_a?(Hash)

    email = attendee['email'].to_s.strip.downcase
    raise InvalidEvent unless email.length <= 160 && URI::MailTo::EMAIL_REGEXP.match?(email)

    updated_at = parse_time(@event['createdAt'])
    start = parse_time(booking['startTime'])
    form = CrmForm.published.find_by!(slug: 'simule')
    form.with_lock do
      sync_booking(form, attendee, email, booking, uid, status, start, updated_at)
    end
  end

  private

  def sync_booking(form, attendee, email, booking, uid, status, start, updated_at)
    pipeline = form.default_pipeline
    phone = attendee['phoneNumber'].presence || booking.dig('responses', 'attendeePhoneNumber', 'value')
    phone = phone.to_s.gsub(/[()\s.-]/, '')
    phone = nil unless phone.match?(/\A\+[1-9]\d{7,14}\z/)
    contact = Contact.find_by(email: email) || (Contact.find_by(phone_number: phone) if phone)
    items = pipeline.pipeline_items
    item = items.find_by('custom_fields -> ? ->> ? = ?', META_KEY, 'uid', uid)
    item ||= items.find_by(contact_id: contact.id, completed_at: nil) if contact
    item ||= new_item(form, pipeline, contact, attendee, email, phone)

    item.with_lock do
      fields = item.custom_fields || {}
      previous = fields[META_KEY] || {}
      return if previous['updated_at'] && updated_at <= parse_time(previous['updated_at'])
      return if status == 'Cancelada' && previous['uid'].present? && previous['uid'] != uid

      local = start.in_time_zone('America/Sao_Paulo').strftime('%d/%m/%Y às %H:%M')
      item.update!(custom_fields: fields.merge(
        SUMMARY_KEY => "#{status} · #{local}",
        META_KEY => { 'uid' => uid, 'status' => status, 'start' => start.iso8601, 'updated_at' => updated_at.iso8601(6) }
      ))
    end
  end

  def new_item(form, pipeline, contact, attendee, email, phone)
    stage = form.default_stage || pipeline.pipeline_stages.order(:position).first!
    if contact
      return pipeline.pipeline_items.create!(contact: contact, pipeline_stage: stage, entered_at: Time.current)
    end

    name = attendee['name'].to_s.strip.first(120).presence || email
    result = Public::Leads::CreationService.new(lead_params: {
      contact: { name: name, email: email, phone_number: phone },
      deal: { pipeline_id: pipeline.id, stage_id: stage.id },
      metadata: { form_slug: form.slug, lead_source: 'cal_com' }
    }).perform
    result[:pipeline_item] || raise(WriteFailure)
  end

  def parse_time(value)
    Time.iso8601(value.to_s)
  rescue ArgumentError
    raise InvalidEvent
  end
end
