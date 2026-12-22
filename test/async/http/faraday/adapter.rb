# frozen_string_literal: true

# Released under the MIT License.
# Copyright, 2018-2026, by Samuel Williams.
# Copyright, 2018, by Andreas Garnaes.
# Copyright, 2019, by Denis Talakevich.
# Copyright, 2019-2020, by Igor Sidorov.
# Copyright, 2023, by Genki Takiuchi.
# Copyright, 2024, by Jacob Frautschi.
# Copyright, 2025, by Nikolaos Anastopoulos.

require "async/http/faraday"

require "sus/fixtures/async/reactor_context"
require "sus/fixtures/async/http/server_context"

require "faraday"
require "faraday/multipart"
require "faraday/retry"

require "protocol/http/body/file"
require "protocol/http1/error"
require "protocol/http2/error"
require "protocol/multipart"

describe Async::HTTP::Faraday::Adapter do
	def get_response(url = bound_url, path = "/index", adapter_options: {})
		connection = Faraday.new(url) do |builder|
			builder.adapter :async_http, **adapter_options
		end
		
		connection.get(path)
	ensure
		connection&.close
	end
	
	with "#timeout" do
		it "can set timeout" do
			connection = Faraday.new do |builder|
				builder.adapter :async_http, timeout: 0.05
			end
			
			adapter = connection.builder.app
			
			expect(adapter).to have_attributes(
				timeout: be == 0.05
			)
		end
	end
	
	with "#read_timeout" do
		it "can set read timeout" do
			connection = Faraday.new do |builder|
				builder.adapter :async_http, read_timeout: 0.05
			end
			
			adapter = connection.builder.app
			
			expect(adapter).to have_attributes(
				read_timeout: be == 0.05
			)
		end
	end
	
	with "a local http server" do
		include Sus::Fixtures::Async::HTTP::ServerContext
		
		with "basic http server" do
			let(:app) do
				Protocol::HTTP::Middleware.for do |request|
					Protocol::HTTP::Response[200, {}, ["Hello World"]]
				end
			end
			
			it "client can get resource" do
				expect(get_response.body).to be == "Hello World"
			end
			
			it "can make several requests on several threads" do
				connection = Faraday.new(bound_url) do |builder|
					builder.adapter :async_http
				end
				
				threads = []
				
				10.times do
					threads << Thread.new do
						10.times do
							response = connection.get("/index")
							expect(response).to be(:success?)
						end
					end
				end
				
				threads.each(&:join)
			end
		end
		
		with "utf-8 response body" do
			let(:app) do
				Protocol::HTTP::Middleware.for do |request|
					Protocol::HTTP::Response[200, {"content-type" => "text/html; charset=utf-8"}, ["こんにちは世界"]]
				end
			end
			
			it "client can get responce with respect to content-type encoding" do
				body = get_response.body
				
				expect(body.encoding).to be == Encoding::UTF_8
				expect(body).to be == "こんにちは世界"
			end
		end
		
		with "a large response body" do
			let(:large_response_size) {65536}
			
			let(:app) do
				Protocol::HTTP::Middleware.for do |request|
					Protocol::HTTP::Response[200, {}, ["." * large_response_size]]
				end
			end
			
			it "properly handles chunked responses" do
				expect(get_response.body.bytesize).to be == large_response_size
			end
		end
		
		with "a no content response" do
			let(:app) do
				Protocol::HTTP::Middleware.for do |request|
					Protocol::HTTP::Response[204]
				end
			end
			
			it "properly handles no content responses" do
				expect(get_response.body).to be == ""
			end
		end
		
		with "a slow response" do
			let(:app) do
				Protocol::HTTP::Middleware.for do |request|
					sleep(0.1)
					Protocol::HTTP::Response[200, {}, ["Hello World"]]
				end
			end
			
			it "client can get resource" do
				expect(get_response.body).to be == "Hello World"
			end
			
			it "raises an exception if request times out" do
				expect do
					get_response(adapter_options: {timeout: 0.05})
				end.to raise_exception(Faraday::TimeoutError)
			end
		end
		
		with "a post request" do
			let(:app) do
				Protocol::HTTP::Middleware.for do |request|
					Protocol::HTTP::Response[200, {}, [request.read]]
				end
			end
			
			it "can post data" do
				response = Faraday.new do |builder|
					builder.adapter :async_http
				end.post(bound_url, "Hello World")
				
				expect(response.body).to be == "Hello World"
			end
			
			it "can use a url-encoded body" do
				response = Faraday.new do |builder|
					builder.request :url_encoded
					builder.adapter :async_http
				end.post(bound_url, text: "Hello World")
				
				expect(response.body).to be == "text=Hello+World"
			end
			
			it "can use a ::Protocol::HTTP::Body::Readable body" do
				readable = ::Protocol::HTTP::Body::File.new(File.open(__FILE__, "r"), 0...128)
				
				response = Faraday.new do |builder|
					builder.adapter :async_http
				end.post(bound_url, readable)
				
				expect(response.body).to be == File.read(__FILE__, 128)
			end
		end
		
		with "a config block" do
			it "invokes the config block" do
				config_block_invoked = false
				
				adapter = Faraday.new do |builder|
					builder.adapter :async_http do |client|
						config_block_invoked = true; client
					end
				end
				
				adapter.get(bound_url)
				
				expect(config_block_invoked).to be == true
			end
		end
		
		with "a streaming response" do
			let(:app) do
				Protocol::HTTP::Middleware.for do |request|
					body = ::Async::HTTP::Body::Writable.new
					
					Async do
						3.times do |i|
							body.write("chunk#{i}")
						end
					ensure
						body.close_write
					end
					
					Protocol::HTTP::Response[200, {}, body]
				end
			end
			
			it "can stream response" do
				client = Faraday.new do |builder|
					builder.adapter :async_http
				end
				
				streamed = []
				env = nil
				
				response = client.get(bound_url) do |request|
					request.options.on_data = proc do |chunk, size, block_env|
						streamed << [chunk, size]
						env ||= block_env
					end
				end
				
				expect(response.body).to be(:empty?)
				expect(streamed).to be == [["chunk0", 6], ["chunk1", 12], ["chunk2", 18]]
				expect(env).to be_a(Faraday::Env)
				expect(env).to have_attributes(status: be == 200)
			end
		end
	end
	
	with "a local server" do
		include Sus::Fixtures::Async::HTTP::ServerContext
		
		let(:app) do
			Protocol::HTTP::Middleware.for do |request|
				Protocol::HTTP::Response[200, {}, ["#{request.method} #{request.path}"]]
			end
		end
		
		it "can get a resource within a reactor" do
			response = get_response(bound_url, "/search?q=cats")
			
			expect(response).to be(:success?)
			expect(response.body).to be == "GET /search?q=cats"
		end
		
		it "works without top level reactor" do
			# The server runs in the test's reactor, so make the request from a thread without one:
			response = Thread.new do
				raise "Unexpected reactor!" if Async::Task.current?
				
				get_response(bound_url, "/search?q=ruby")
			end.value
			
			expect(response).to be(:success?)
			expect(response.body).to be == "GET /search?q=ruby"
		end
		
		it "works without initial url and trailing slash (compatibility with the original behaviour)" do
			expect(URI(bound_url).path).to be(:empty?)
			
			response = Faraday.new do |builder|
				builder.adapter :async_http
			end.get(bound_url)
			
			expect(response).to be(:success?)
			expect(response.body).to be == "GET /"
		end
	end
	
	[
		Protocol::HTTP::Error.new("The HTTP exchange failed!"),
		Protocol::HTTP::RemoteError.new("The remote endpoint failed!"),
		Protocol::HTTP::RefusedError.new("The request was refused!"),
		Protocol::HTTP1::Error.new("The HTTP/1 exchange failed!"),
		Protocol::HTTP1::ContentLengthError.new("The response body was truncated!"),
		Protocol::HTTP2::Error.new("The HTTP/2 exchange failed!"),
		Protocol::HTTP2::StreamError.for(Protocol::HTTP2::Error::INTERNAL_ERROR),
		Protocol::HTTP2::StreamError.for(Protocol::HTTP2::Error::CANCEL),
		Protocol::HTTP2::GoawayError.for(Protocol::HTTP2::Error::INTERNAL_ERROR),
	].each do |error|
		with "#{error.class}: #{error.message}", unique: "#{error.class}: #{error.message}" do
			it "can retry using Faraday middleware while preserving the cause" do
				attempts = 0
				failures = []
				client = Object.new
				client.define_singleton_method(:call) do |request|
					attempts += 1
					
					if attempts == 1
						body = Protocol::HTTP::Body::Writable.new
						body.close_write(error)
						Protocol::HTTP::Response[200, {}, body]
					else
						Protocol::HTTP::Response[200, {}, ["Hello World"]]
					end
				end
				
				clients = Object.new
				clients.define_singleton_method(:with_client) do |endpoint, &block|
					block.call(client)
				end
				clients.define_singleton_method(:close){}
				
				connection = Faraday.new("https://example.com") do |builder|
					builder.request :retry, max: 1, exceptions: [Faraday::ConnectionFailed],
						retry_block: proc{|exception:, **| failures << exception}
					builder.adapter :async_http, clients: proc{clients}
				end
				
				response = connection.get("/")
				
				expect(response.body).to be == "Hello World"
				expect(attempts).to be == 2
				expect(failures.size).to be == 1
				expect(failures.first).to be_a(Faraday::ConnectionFailed).and(
					have_attributes(cause: be_equal(error))
				)
			ensure
				connection&.close
			end
		end
	end
	
	with "a multi-part post body" do
		include Sus::Fixtures::Async::HTTP::ServerContext
		
		let(:app) do
			Protocol::HTTP::Middleware.for do |request|
				# Parse the multipart body and extract file content
				content_type = request.headers["content-type"]
				boundary = content_type[/boundary=(.+)$/, 1]
				
				body_content = request.read
				readable = StringIO.new(body_content)
				parser = Protocol::Multipart::Parser.new(readable, boundary)
				
				files = {}
				
				parser.each do |part|
					# Extract the field name from Content-Disposition header
					if name = part.headers["content-disposition"]["name"]
						content = String.new
						part.each{|chunk| content << chunk}
						files[name] = content
					end
				end
				
				response_body = JSON.generate({"files" => files})
				Protocol::HTTP::Response[200, {"content-type" => "application/json"}, [response_body]]
			end
		end
		
		it "can use a multi-part post body" do
			connection = Faraday.new(bound_url) do |builder|
				builder.request :multipart
				builder.adapter :async_http
			end
			
			response = connection.post("/") do |request|
				request.body = {"myfile" => Faraday::Multipart::FilePart.new(StringIO.new("file content"), "text/plain", "file.txt")}
			end
			
			body = JSON.parse(response.body)
			expect(body["files"]["myfile"]).to be == "file content"
		end
	end
	
	with "no server" do
		it "wraps underlying exceptions into Faraday analogs" do
			expect do
				get_response("http://localhost:1", "/index")
			end.to raise_exception(Faraday::ConnectionFailed)
		end
	end
end
