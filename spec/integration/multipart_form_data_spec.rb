require 'json'
require 'webrick'
require 'spec_helper'
require 'webmock/rspec'
require 'worldline/acquiring/sdk/communicator'
require 'worldline/acquiring/sdk/authentication/authenticator'
require 'worldline/acquiring/sdk/communication/default_connection'
require 'worldline/acquiring/sdk/communication/metadata_provider'
require 'worldline/acquiring/sdk/communication/multipart_form_data_object'
require 'worldline/acquiring/sdk/communication/multipart_form_data_request'
require 'worldline/acquiring/sdk/communication/response_exception'
require 'worldline/acquiring/sdk/domain/data_object'
require 'worldline/acquiring/sdk/domain/uploadable_file'
require 'worldline/acquiring/sdk/json/default_marshaller'

module MultipartFormDataSpecSupport
  AUTHORIZATION = 'Bearer test-token'.freeze
  REQUEST_TIMEOUT_SECONDS = 5

  MockResponse = Struct.new(:status, :content_type, :body)
  # headers is a Hash with lower-case header names; body is a binary String
  RecordedRequest = Struct.new(:method, :path, :headers, :body)
  # headers is a Hash with lower-case header names; content is a binary String
  MultipartPart = Struct.new(:name, :file_name, :headers, :content)

  def create_communicator(server)
    connection = Worldline::Acquiring::SDK::Communication::DefaultConnection.new({ connect_timeout: 5, socket_timeout: 10 })
    metadata_provider = Worldline::Acquiring::SDK::Communication::MetadataProvider.new('Worldline')
    Worldline::Acquiring::SDK::Communicator.new(server.url, connection, StubAuthenticator.new, metadata_provider,
                                                Worldline::Acquiring::SDK::JSON::DefaultMarshaller.instance)
  end

  def uploadable_file(file_name, content, content_type)
    Worldline::Acquiring::SDK::Domain::UploadableFile.new(file_name, content, content_type)
  end

  def create_file_and_value_multipart
    multipart = Worldline::Acquiring::SDK::Communication::MultipartFormDataObject.new
    multipart.add_file 'file', uploadable_file('file.txt', 'file-content', 'text/plain')
    multipart.add_value 'value', 'Hello World'
    multipart
  end

  def post_and_take_parts(multipart)
    response = communicator.post('/post', nil, nil, multipart, EchoResponse, nil)
    expect(response).not_to be_nil
    take_multipart_request('POST', '/post', multipart)
  end

  def take_multipart_request(expected_method, expected_path, multipart)
    request = server.take_request
    expect(request).not_to be_nil, 'no request was received by the mock server'
    expect(request.method).to eq expected_method
    expect(request.path).to eq expected_path
    expect(request.headers['authorization']).to eq AUTHORIZATION
    expect(request.headers['content-type']).to eq multipart.content_type
    MultipartFormDataSpecSupport.parse_multipart(request)
  end

  def expect_file_and_value_echoed(form, files)
    expect(form).to eq('value' => 'Hello World')
    expect(files).to eq('file' => 'file-content')
  end

  def expect_file_and_value_request(expected_method, expected_path, multipart)
    parts = take_multipart_request(expected_method, expected_path, multipart)
    expect(parts.size).to eq 2
    expect_file_part(parts, 'file', 'file.txt', 'text/plain', 'file-content')
    expect_value_part(parts, 'value', 'Hello World')
  end

  def expect_file_part(parts, name, file_name, content_type, content)
    expect(parts).to have_key(name)
    part = parts[name]
    expect(part.file_name).to eq file_name
    expect(part.headers['content-type']).to eq content_type
    expect(part.content).to eq content.b
  end

  def expect_value_part(parts, name, value)
    expect(parts).to have_key(name)
    part = parts[name]
    expect(part.file_name).to be_nil
    expect(part.content.dup.force_encoding('UTF-8')).to eq value
  end

  # Parses the body of a multipart/form-data request into its parts, keyed by name.
  # Each part is the content between two boundary delimiters: CRLF, headers, CRLF CRLF, content, CRLF.
  # Raises ArgumentError if the body is not a valid multipart/form-data body.
  def self.parse_multipart(request)
    content_type = request.headers['content-type'].to_s
    boundary_match = /;\s*boundary="?([^";]+)"?/i.match(content_type)
    raise ArgumentError, "Content-Type has no boundary: #{content_type}" unless boundary_match

    body = request.body
    crlf = "\r\n".b
    delimiter = "--#{boundary_match[1]}".b
    raise ArgumentError, 'body does not start with the boundary delimiter' unless body.start_with?(delimiter + crlf)

    close_index = body.rindex(delimiter + '--'.b)
    raise ArgumentError, 'body does not contain the closing boundary delimiter' if close_index.nil?

    parts = {}
    # the first segment is the (empty) preamble before the first delimiter
    body[0, close_index].split(delimiter, -1).drop(1).each do |segment|
      raise ArgumentError, 'part is not enclosed in CRLF' unless segment.start_with?(crlf) && segment.end_with?(crlf)

      raw_part = segment[2...-2]
      header_end = raw_part.index(crlf + crlf)
      raise ArgumentError, 'part has no header separator' if header_end.nil?

      headers = {}
      raw_part[0, header_end].dup.force_encoding('UTF-8').split("\r\n").each do |header_line|
        header_name, separator, header_value = header_line.partition(':')
        raise ArgumentError, "invalid part header: #{header_line}" if separator.empty? || header_name.empty?

        headers[header_name.strip.downcase] = header_value.strip
      end

      content_disposition = headers['content-disposition'].to_s
      raise ArgumentError, "unexpected Content-Disposition: #{content_disposition}" unless content_disposition.downcase.start_with?('form-data')

      name_match = /;\s*name="([^"]*)"/i.match(content_disposition)
      raise ArgumentError, "Content-Disposition has no name: #{content_disposition}" unless name_match

      name = name_match[1]
      raise ArgumentError, "duplicate part: #{name}" if parts.key?(name)

      file_name_match = /;\s*filename="([^"]*)"/i.match(content_disposition)
      parts[name] = MultipartPart.new(name, file_name_match && file_name_match[1], headers, raw_part[(header_end + 4)..])
    end
    parts
  end

  def self.create_echo_response(request)
    echo = { 'method' => request.method, 'path' => request.path, 'form' => {}, 'files' => {} }
    if request.headers['content-type'].to_s.downcase.start_with?('multipart/form-data')
      begin
        parse_multipart(request).each do |name, part|
          target = part.file_name.nil? ? echo['form'] : echo['files']
          target[name] = part.content.dup.force_encoding('UTF-8').scrub
        end
      rescue ArgumentError => e
        return MockResponse.new(400, 'application/json', JSON.generate('error' => e.message))
      end
    end
    MockResponse.new(200, 'application/json', JSON.generate(echo))
  end

  class StubAuthenticator < Worldline::Acquiring::SDK::Authentication::Authenticator
    def get_authorization(_http_method, _resource_uri, _request_headers)
      AUTHORIZATION
    end
  end

  # A local HTTP server that records every request it receives.
  # It answers with the next queued response, or with an echo of the received values and files if no response is queued.
  class MockHttpServer
    def initialize
      @requests = Thread::Queue.new
      @responses = Thread::Queue.new
      # Port 0 lets the OS pick a free port; WEBrick then stores the actual port in its configuration
      @server = WEBrick::HTTPServer.new(BindAddress: '127.0.0.1', Port: 0,
                                        Logger: WEBrick::Log.new(File::NULL), AccessLog: [])
      @server.mount('/', MockServlet, self)
      @thread = Thread.new { @server.start }
    end

    def url
      "http://127.0.0.1:#{@server.config[:Port]}"
    end

    def stop
      @server.shutdown
      @thread.join(REQUEST_TIMEOUT_SECONDS)
    end

    def enqueue(response)
      @responses << response
    end

    # Returns the next received request, or nil if no request is received within the timeout
    def take_request
      @requests.pop(timeout: REQUEST_TIMEOUT_SECONDS)
    end

    def record(request)
      # record the request before responding, so it can be taken as soon as the client received the response
      @requests << request
      @responses.empty? ? MultipartFormDataSpecSupport.create_echo_response(request) : @responses.pop
    end
  end

  class MockServlet < WEBrick::HTTPServlet::AbstractServlet
    def initialize(server, mock)
      super(server)
      @mock = mock
    end

    def do_GET(request, response)
      handle(request, response)
    end

    def do_POST(request, response)
      handle(request, response)
    end

    def do_PUT(request, response)
      handle(request, response)
    end

    def do_DELETE(request, response)
      handle(request, response)
    end

    private

    def handle(request, response)
      headers = {}
      request.header.each { |name, values| headers[name.downcase] = values.join(', ') }
      recorded = RecordedRequest.new(request.request_method, request.unparsed_uri, headers, (request.body || '').b)

      mock_response = @mock.record(recorded)
      response.status = mock_response.status
      response['Content-Type'] = mock_response.content_type
      response.body = mock_response.body
    end
  end
end

class EchoResponse < Worldline::Acquiring::SDK::Domain::DataObject
  @form = nil
  @files = nil

  attr_reader :form
  attr_reader :files

  def from_hash(hash)
    super
    @form = hash['form'] if hash.key? 'form'
    @files = hash['files'] if hash.key? 'files'
  end
end

class MultipartFormDataObjectWrapper < Worldline::Acquiring::SDK::Communication::MultipartFormDataRequest
  @multipart = nil

  attr_reader :multipart

  def initialize(multipart)
    @multipart = multipart
  end

  def to_multipart_form_data_object
    @multipart
  end
end

# These specs verify the multipart/form-data requests that the SDK puts on the wire, using a local mock server.
describe 'multipart/form-data support' do
  include MultipartFormDataSpecSupport

  before(:context) { WebMock.disable_net_connect!(allow_localhost: true) }
  after(:context) { WebMock.disable_net_connect! }

  let(:server) { MultipartFormDataSpecSupport::MockHttpServer.new }
  let(:communicator) { create_communicator(server) }

  after do
    communicator.close
    server.stop
  end

  it 'Can send a Multipart Form Data Object POST upload with a response' do
    multipart = create_file_and_value_multipart

    response = communicator.post('/post', nil, nil, multipart, EchoResponse, nil)

    expect_file_and_value_echoed(response.form, response.files)
    expect_file_and_value_request('POST', '/post', multipart)
  end

  it 'Can send a Multipart Form Data Request POST upload with a response' do
    multipart = create_file_and_value_multipart

    response = communicator.post('/post', nil, nil, MultipartFormDataObjectWrapper.new(multipart), EchoResponse, nil)

    expect_file_and_value_echoed(response.form, response.files)
    expect_file_and_value_request('POST', '/post', multipart)
  end

  it 'Can send a Multipart Form Data Object POST upload with a binary response' do
    multipart = create_file_and_value_multipart

    data = nil
    communicator.post_with_binary_response('/post', nil, nil, multipart, nil) do |_, content|
      data = content.read.force_encoding('UTF-8')
    end
    echo = JSON.parse(data)

    expect_file_and_value_echoed(echo['form'], echo['files'])
    expect_file_and_value_request('POST', '/post', multipart)
  end

  it 'Can send a Multipart Form Data Request POST upload with a binary response' do
    multipart = create_file_and_value_multipart

    data = nil
    communicator.post_with_binary_response('/post', nil, nil, MultipartFormDataObjectWrapper.new(multipart), nil) do |_, content|
      data = content.read.force_encoding('UTF-8')
    end
    echo = JSON.parse(data)

    expect_file_and_value_echoed(echo['form'], echo['files'])
    expect_file_and_value_request('POST', '/post', multipart)
  end

  it 'Can send a Multipart Form Data Object PUT upload with a response' do
    multipart = create_file_and_value_multipart

    response = communicator.put('/put', nil, nil, multipart, EchoResponse, nil)

    expect_file_and_value_echoed(response.form, response.files)
    expect_file_and_value_request('PUT', '/put', multipart)
  end

  it 'Can send a Multipart Form Data Request PUT upload with a response' do
    multipart = create_file_and_value_multipart

    response = communicator.put('/put', nil, nil, MultipartFormDataObjectWrapper.new(multipart), EchoResponse, nil)

    expect_file_and_value_echoed(response.form, response.files)
    expect_file_and_value_request('PUT', '/put', multipart)
  end

  it 'Can send a Multipart Form Data Object PUT upload with a binary response' do
    multipart = create_file_and_value_multipart

    data = nil
    communicator.put_with_binary_response('/put', nil, nil, multipart, nil) do |_, content|
      data = content.read.force_encoding('UTF-8')
    end
    echo = JSON.parse(data)

    expect_file_and_value_echoed(echo['form'], echo['files'])
    expect_file_and_value_request('PUT', '/put', multipart)
  end

  it 'Can send a Multipart Form Data Request PUT upload with a binary response' do
    multipart = create_file_and_value_multipart

    data = nil
    communicator.put_with_binary_response('/put', nil, nil, MultipartFormDataObjectWrapper.new(multipart), nil) do |_, content|
      data = content.read.force_encoding('UTF-8')
    end
    echo = JSON.parse(data)

    expect_file_and_value_echoed(echo['form'], echo['files'])
    expect_file_and_value_request('PUT', '/put', multipart)
  end

  it 'Can send two files' do
    multipart = Worldline::Acquiring::SDK::Communication::MultipartFormDataObject.new
    multipart.add_file 'firstFile', uploadable_file('first.txt', 'firstContent', 'text/plain')
    multipart.add_file 'secondFile', uploadable_file('second.txt', 'secondContent', 'text/plain')

    parts = post_and_take_parts(multipart)

    expect(parts.size).to eq 2
    expect_file_part(parts, 'firstFile', 'first.txt', 'text/plain', 'firstContent')
    expect_file_part(parts, 'secondFile', 'second.txt', 'text/plain', 'secondContent')
  end

  it 'Can send three files with different content types' do
    multipart = Worldline::Acquiring::SDK::Communication::MultipartFormDataObject.new
    multipart.add_file 'textFile', uploadable_file('file.txt', 'text', 'text/plain')
    multipart.add_file 'jsonFile', uploadable_file('file.json', '{"key": "json"}', 'application/json')
    multipart.add_file 'xmlFile', uploadable_file('file.xml', '<key>xml</key>', 'application/xml')

    parts = post_and_take_parts(multipart)

    expect(parts.size).to eq 3
    expect_file_part(parts, 'textFile', 'file.txt', 'text/plain', 'text')
    expect_file_part(parts, 'jsonFile', 'file.json', 'application/json', '{"key": "json"}')
    expect_file_part(parts, 'xmlFile', 'file.xml', 'application/xml', '<key>xml</key>')
  end

  it 'Can send two values' do
    multipart = Worldline::Acquiring::SDK::Communication::MultipartFormDataObject.new
    multipart.add_value 'firstKey', 'firstValue'
    multipart.add_value 'secondKey', 'secondValue'

    parts = post_and_take_parts(multipart)

    expect(parts.size).to eq 2
    expect_value_part(parts, 'firstKey', 'firstValue')
    expect_value_part(parts, 'secondKey', 'secondValue')
  end

  it 'Can send three values' do
    multipart = Worldline::Acquiring::SDK::Communication::MultipartFormDataObject.new
    multipart.add_value 'name', 'John'
    multipart.add_value 'age', '30'
    multipart.add_value 'city', 'NYC'

    parts = post_and_take_parts(multipart)

    expect(parts.size).to eq 3
    expect_value_part(parts, 'name', 'John')
    expect_value_part(parts, 'age', '30')
    expect_value_part(parts, 'city', 'NYC')
  end

  it 'Can send a non-ASCII value' do
    multipart = Worldline::Acquiring::SDK::Communication::MultipartFormDataObject.new
    multipart.add_value 'greeting', 'Hello, Šđčćž €'

    parts = post_and_take_parts(multipart)

    expect(parts.size).to eq 1
    expect_value_part(parts, 'greeting', 'Hello, Šđčćž €')
  end

  it 'Can send a single file without values' do
    multipart = Worldline::Acquiring::SDK::Communication::MultipartFormDataObject.new
    multipart.add_file 'document', uploadable_file('doc.pdf', 'doc content', 'application/pdf')

    parts = post_and_take_parts(multipart)

    expect(parts.size).to eq 1
    expect_file_part(parts, 'document', 'doc.pdf', 'application/pdf', 'doc content')
  end

  it 'Can send a single value without files' do
    multipart = Worldline::Acquiring::SDK::Communication::MultipartFormDataObject.new
    multipart.add_value 'message', 'Hello'

    parts = post_and_take_parts(multipart)

    expect(parts.size).to eq 1
    expect_value_part(parts, 'message', 'Hello')
  end

  [
    ['pdf', 'document.pdf', 'application/pdf', 'pdf content'],
    ['image', 'photo.jpg', 'image/jpeg', 'image content'],
    ['data', 'data.json', 'application/json', '{"key": "value"}']
  ].each do |parameter_name, file_name, content_type, content|
    it "Can send a file with content type #{content_type}" do
      multipart = Worldline::Acquiring::SDK::Communication::MultipartFormDataObject.new
      multipart.add_file parameter_name, uploadable_file(file_name, content, content_type)

      parts = post_and_take_parts(multipart)

      expect(parts.size).to eq 1
      expect_file_part(parts, parameter_name, file_name, content_type, content)
    end
  end

  it 'Can send a binary file' do
    content = (0...(64 * 1024)).map { |i| i % 256 }.pack('C*')
    multipart = Worldline::Acquiring::SDK::Communication::MultipartFormDataObject.new
    # a binary String, not an IO: WebMock's HTTPClient adapter reads the request body to build its request signature,
    # which would leave an IO at EOF before HTTPClient sends it
    multipart.add_file 'binary', uploadable_file('data.bin', content, 'application/octet-stream')

    parts = post_and_take_parts(multipart)

    expect(parts.size).to eq 1
    expect_file_part(parts, 'binary', 'data.bin', 'application/octet-stream', content)
  end

  it 'Raises a ResponseException for a JSON error response' do
    error_body = '{"status": 400, "title": "Bad Request"}'
    server.enqueue(MultipartFormDataSpecSupport::MockResponse.new(400, 'application/json', error_body))

    multipart = Worldline::Acquiring::SDK::Communication::MultipartFormDataObject.new
    multipart.add_file 'file', uploadable_file('file.txt', 'file-content', 'text/plain')

    expect { communicator.post('/post', nil, nil, multipart, EchoResponse, nil) }
      .to raise_error(Worldline::Acquiring::SDK::Communication::ResponseException) { |e|
        expect(e.status_code).to eq 400
        expect(e.body).to eq error_body
      }

    parts = take_multipart_request('POST', '/post', multipart)
    expect(parts.size).to eq 1
    expect_file_part(parts, 'file', 'file.txt', 'text/plain', 'file-content')
  end
end
