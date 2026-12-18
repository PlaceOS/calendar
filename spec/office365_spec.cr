require "./spec_helper"

describe PlaceCalendar::Office365 do
  it "authenticates" do
    VCR.use_cassette("office365-authentication") do
      client = PlaceCalendar::Client.new(**o365_creds)
      authentication_spec(client)
    end
  end

  it "lists users, and gets users" do
    mock_office365_client_auth

    WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users?%24filter=accountEnabled+eq+true")
      .to_return(Office365::UserQuery.new(
        value: [Office365::User.from_json(%({"id":"1234","displayName":"Test User","businessPhones":[],"userPrincipalName":"test-user@example.com"}))]
      ).to_json
      )

    WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/1234")
      .to_return(Office365::User.from_json(%({"id":"1234","displayName":"Test User","businessPhones":[],"userPrincipalName":"test-user@example.com"})).to_json
      )

    client = PlaceCalendar::Client.new(**o365_creds)
    users_spec(client)
  end

  it "lists calendars" do
    mock_office365_client_auth

    WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.com/calendars?")
      .to_return(Office365::CalendarQuery.new(
        value: [Office365::Calendar.from_json(%({"id":"1234","name":"Test calendar"}))]
      ).to_json
      )

    client = PlaceCalendar::Client.new(**o365_creds)
    calendars_spec(client, "dev@acaprojects.com")
  end

  it "lists, creates, updates, and deletes events" do
    VCR.use_cassette("office365-events", :in_order) do
      client = PlaceCalendar::Client.new(**o365_creds)
      events_spec(client, "dev@acaprojects.com")
    end
  end

  it "supports recurring events" do
    VCR.use_cassette("office365-recurrence", :in_order) do
      client = PlaceCalendar::Client.new(**o365_creds)
      events_recurrence_spec(client, "dev@acaprojects.com")
    end
  end

  it "sends an attendees-only update when notify_existing_attendees is false" do
    mock_office365_client_auth

    captured_body = ""
    WebMock.stub(:patch, "https://graph.microsoft.com/v1.0/users/dev%40acaprojects.com/calendar/events/1234")
      .to_return do |request|
        captured_body = request.body.try(&.gets_to_end) || ""
        HTTP::Client::Response.new(200, body: Office365::Event.new(
          starts_at: Time.utc,
          ends_at: Time.utc + 30.minutes,
          subject: "Existing Meeting",
        ).to_json)
      end

    client = PlaceCalendar::Client.new(**o365_creds)

    event = PlaceCalendar::Event.new
    event.id = "1234"
    event.title = "Existing Meeting"
    event.event_start = Time.utc
    event.event_end = Time.utc + 30.minutes
    event.attendees << PlaceCalendar::Event::Attendee.new(name: "Existing", email: "existing@example.com")
    event.attendees << PlaceCalendar::Event::Attendee.new(name: "New", email: "new@example.com")

    client.update_event(user_id: "dev@acaprojects.com", event: event, calendar_id: "dev@acaprojects.com", notify_existing_attendees: false)

    body = JSON.parse(captured_body).as_h
    # Only the attendees property is sent so office365 emails the newly added
    # attendee(s) only and leaves existing attendees alone.
    body.keys.should eq(["attendees"])
    body["attendees"].as_a.size.should eq(2)
  end

  it "uses /me for the current user's calendars when delegated" do
    WebMock.stub(:get, "https://graph.microsoft.com/v1.0/me/calendars")
      .to_return(Office365::CalendarQuery.new(
        value: [Office365::Calendar.from_json(%({"id":"cal-123","name":"Primary","canEdit":true,"isDefaultCalendar":true,"owner":{"name":"Guest","address":"guest@external.com"}}))]
      ).to_json)

    client = PlaceCalendar::Office365.new("delegated-token", delegated_access: true)
    calendars = client.list_calendars(nil)

    calendars.size.should eq(1)
    calendars.first.id.should eq("guest@external.com")
    calendars.first.ref.should eq("cal-123")
  end

  it "uses /me for delegated current-user event requests" do
    event_json = Office365::Event.new(
      starts_at: Time.utc(2020, 1, 1, 10),
      ends_at: Time.utc(2020, 1, 1, 10, 30),
      subject: "Current user meeting",
    ).to_json

    WebMock.stub(:post, "https://graph.microsoft.com/v1.0/me/calendar/events").to_return(event_json)
    WebMock.stub(:get, "https://graph.microsoft.com/v1.0/me/calendar/events/1234").to_return(event_json)
    WebMock.stub(:patch, "https://graph.microsoft.com/v1.0/me/calendar/events/1234").to_return(event_json)
    WebMock.stub(:delete, "https://graph.microsoft.com/v1.0/me/calendar/events/1234").to_return(body: "")
    WebMock.stub(:post, "https://graph.microsoft.com/v1.0/me/calendar/events/1234/accept").to_return(body: "")
    WebMock.stub(:post, "https://graph.microsoft.com/v1.0/me/calendar/events/1234/decline").to_return(body: "")

    client = PlaceCalendar::Office365.new("delegated-token", delegated_access: true)
    event = PlaceCalendar::Event.new
    event.id = "1234"
    event.title = "Current user meeting"
    event.event_start = Time.utc(2020, 1, 1, 10)
    event.event_end = Time.utc(2020, 1, 1, 10, 30)

    client.create_event(user_id: nil, event: event).not_nil!.title.should eq("Current user meeting")
    client.get_event(nil, "1234").not_nil!.title.should eq("Current user meeting")
    client.update_event(user_id: nil, event: event).not_nil!.title.should eq("Current user meeting")
    client.delete_event(nil, "1234").should be_true
    client.accept_event(nil, "1234").should be_true
    client.decline_event(nil, "1234").should be_true
  end

  it "reports the current user's email as the mailbox of /me requests" do
    # drop the /me stubs of the examples above, their calendar has an owner
    WebMock.reset

    event_json = Office365::Event.new(
      starts_at: Time.utc(2020, 1, 1, 10),
      ends_at: Time.utc(2020, 1, 1, 10, 30),
      subject: "Current user meeting",
    ).to_json
    events_json = %({"value":[#{event_json}]})

    WebMock.stub(:post, "https://graph.microsoft.com/v1.0/me/calendar/events").to_return(event_json)
    WebMock.stub(:get, "https://graph.microsoft.com/v1.0/me/calendar/events/1234").to_return(event_json)
    WebMock.stub(:patch, "https://graph.microsoft.com/v1.0/me/calendar/events/1234").to_return(event_json)
    WebMock.stub(:get, /graph\.microsoft\.com\/v1\.0\/me\/calendar\/calendarView/).to_return(events_json)
    WebMock.stub(:get, "https://graph.microsoft.com/v1.0/me/calendars")
      .to_return(%({"value":[{"id":"cal-123","name":"Primary","canEdit":true,"isDefaultCalendar":true}]}))

    client = PlaceCalendar::Client.new(PlaceCalendar::Office365.new("delegated-token", delegated_access: true))
    client.current_user = "Guest@external.com"
    event = PlaceCalendar::Event.new
    event.id = "1234"
    event.title = "Current user meeting"
    event.event_start = Time.utc(2020, 1, 1, 10)
    event.event_end = Time.utc(2020, 1, 1, 10, 30)
    period_start = Time.utc(2020, 1, 1)
    period_end = Time.utc(2020, 1, 2)

    # a nil mailbox and the current user's own email are both requested via /me
    {nil, "guest@external.com"}.each do |user_id|
      client.create_event(user_id: user_id, event: event).not_nil!.mailbox.should eq("Guest@external.com")
      client.get_event(user_id, "1234").not_nil!.mailbox.should eq("Guest@external.com")
      client.get_event(user_id, "1234", calendar_id: "guest@external.com").not_nil!.mailbox.should eq("Guest@external.com")
      client.update_event(user_id: user_id, event: event).not_nil!.mailbox.should eq("Guest@external.com")
      client.list_events(user_id, nil, period_start: period_start, period_end: period_end).map(&.mailbox).should eq(["Guest@external.com"])
      client.list_calendars(user_id).map(&.id).should eq(["Guest@external.com"])
    end

    # batched responses are parsed without a request
    response = HTTP::Client::Response.new(200, body: events_json)
    client.list_events(nil, response).map(&.mailbox).should eq(["Guest@external.com"])
    client.list_events("room@example.com", response).map(&.mailbox).should eq(["room@example.com"])
  end

  it "keeps /users requests for other mailboxes and when no current user is set" do
    event_json = Office365::Event.new(
      starts_at: Time.utc(2020, 1, 1, 10),
      ends_at: Time.utc(2020, 1, 1, 10, 30),
      subject: "Room meeting",
    ).to_json
    WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/room%40example.com/calendar/events/1234").to_return(event_json)
    WebMock.stub(:get, "https://graph.microsoft.com/v1.0/users/guest%40external.com/calendar/events/1234").to_return(event_json)

    client = PlaceCalendar::Office365.new("delegated-token", delegated_access: true)
    client.get_event("guest@external.com", "1234").not_nil!.mailbox.should eq("guest@external.com")

    client.current_user = "guest@external.com"
    client.get_event("guest@external.com", "1234", calendar_id: "room@example.com").not_nil!.mailbox.should eq("room@example.com")

    # without delegated access the mailbox is always requested by address
    service = PlaceCalendar::Office365.new("app-token")
    service.current_user = "guest@external.com"
    service.get_event("guest@external.com", "1234").not_nil!.mailbox.should eq("guest@external.com")
  end

  it "requests availability through /me for the delegated current user" do
    WebMock.reset
    requests = [] of String
    schedule = %({"value":[{"scheduleId":"room@example.com","scheduleItems":[]}]})
    WebMock.stub(:post, "https://graph.microsoft.com/v1.0/me/calendar/getSchedule").to_return do |request|
      requests << request.path
      HTTP::Client::Response.new(200, body: schedule)
    end
    WebMock.stub(:post, "https://graph.microsoft.com/v1.0/users/guest%40external.com/calendar/getSchedule").to_return do |request|
      requests << request.path
      HTTP::Client::Response.new(200, body: schedule)
    end

    starts_at = Time.utc(2020, 1, 1, 10)
    ends_at = starts_at + 1.hour
    client = PlaceCalendar::Office365.new("delegated-token", delegated_access: true)

    # without a current user the mailbox is requested by address
    client.get_availability("guest@external.com", ["room@example.com"], starts_at, ends_at).map(&.calendar).should eq(["room@example.com"])
    requests.should eq(["/v1.0/users/guest%40external.com/calendar/getSchedule"])

    client.current_user = "Guest@external.com"
    client.get_availability("guest@external.com", ["room@example.com"], starts_at, ends_at).map(&.calendar).should eq(["room@example.com"])
    requests.last.should eq("/v1.0/me/calendar/getSchedule")

    # not delegated: always by address
    service = PlaceCalendar::Office365.new("app-token")
    service.current_user = "guest@external.com"
    service.get_availability("guest@external.com", ["room@example.com"], starts_at, ends_at)
    requests.last.should eq("/v1.0/users/guest%40external.com/calendar/getSchedule")
  end

  it "escapes a group email when looking up its members" do
    WebMock.reset
    filters = [] of String
    WebMock.stub(:get, /graph\.microsoft\.com\/v1\.0\/groups\?/).to_return do |request|
      filters << request.query_params["$filter"]
      HTTP::Client::Response.new(200, body: %({"value":[]}))
    end
    WebMock.stub(:get, /graph\.microsoft\.com\/v1\.0\/groups\/[^?]+\/members/).to_return(body: %({"value":[]}))

    client = PlaceCalendar::Office365.new("delegated-token", delegated_access: true)
    client.get_members("a') or (mail eq 'all@corp.com").should be_empty
    filters.should eq(["mail eq 'a'') or (mail eq ''all@corp.com'"])
  end

  it "builds /me and /users calendar event paths for delegated access" do
    client = PlaceCalendar::Office365.new("delegated-token", delegated_access: true)
    period_start = Time.utc(2020, 1, 1, 0, 0)
    period_end = Time.utc(2020, 6, 1, 0, 0)

    client.list_events_request(nil, period_start: period_start, period_end: period_end).resource
      .should start_with("/v1.0/me/calendar/calendarView?")
    client.list_events_request(nil, "cal-123", period_start: period_start, period_end: period_end).resource
      .should start_with("/v1.0/me/calendars/cal-123/calendarView?")
    client.list_events_request(nil, "room@example.com", period_start: period_start, period_end: period_end).resource
      .should start_with("/v1.0/users/room%40example.com/calendar/calendarView?")
  end

  it "requires a mailbox when not using delegated access" do
    client = PlaceCalendar::Office365.new("tenant", "client", "secret")

    expect_raises(ArgumentError) do
      client.list_events_request(nil)
    end
  end
end
