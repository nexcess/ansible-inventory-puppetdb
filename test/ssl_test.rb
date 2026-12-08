# frozen_string_literal: true

require 'minitest/autorun'
require 'openssl'
require 'socket'
require 'json'
require 'yaml'
require 'tmpdir'
require 'fileutils'
require 'open3'

# Runs puppetdb.rb against a local TLS server that, like PuppetDB on 8081, presents a cert from a
# private CA and requires a client cert from that CA.
class SslTest < Minitest::Test
  REPO = File.expand_path('..', __dir__)
  FACTS = {
    '/pdb/query/v4/facts/fqdn' => [{ 'certname' => 'uuid-1', 'value' => 'node1.example.com' }],
    '/pdb/query/v4/facts/ipaddress' => [{ 'certname' => 'uuid-1', 'value' => '192.0.2.10' }]
  }.freeze

  def setup
    @dir = Dir.mktmpdir
    @ca_key, @ca = make_ca
    @server_key, @server_cert = issue('localhost', san: 'DNS:localhost')
    client_key, client_cert = issue('client')
    write('ca.pem', @ca.to_pem)
    write('client.pem', client_cert.to_pem)
    write('client.key', client_key.to_pem)
    FileUtils.cp(File.join(REPO, 'puppetdb.rb'), @dir)
    @tcp = TCPServer.new('127.0.0.1', 0)
    @server = Thread.new { serve }
  end

  def teardown
    @server&.kill
    @tcp&.close
    FileUtils.rm_rf(@dir)
  end

  def test_ssl_mode_trusts_the_configured_cacert
    out, err, status = run_inventory('cacert' => path('ca.pem'))
    assert status.success?, "puppetdb.rb failed: #{err}"
    inventory = JSON.parse(out)
    assert_equal ['node1.example.com'], inventory['all']['hosts']
    assert_equal '192.0.2.10', inventory['_meta']['hostvars']['node1.example.com']['ipaddress']
  end

  def test_ssl_mode_rejects_a_server_outside_the_configured_ca
    _other_key, other_ca = make_ca
    write('other_ca.pem', other_ca.to_pem)
    _out, err, status = run_inventory('cacert' => path('other_ca.pem'))
    refute status.success?
    assert_match(/certificate verify failed/, err)
  end

  private

  def run_inventory(overrides)
    server = { 'hostname' => 'localhost', 'port' => @tcp.addr[1], 'ssl' => true,
               'cert' => path('client.pem'), 'key' => path('client.key') }.merge(overrides)
    write('config.yml', { 'puppetdb_servers' => { 'server1' => server }, 'mode' => 'production' }.to_yaml)
    env = { 'BUNDLE_GEMFILE' => File.join(REPO, 'Gemfile') }
    Open3.capture3(env, RbConfig.ruby, path('puppetdb.rb'), '--list', chdir: @dir)
  end

  def serve
    ctx = OpenSSL::SSL::SSLContext.new
    ctx.cert = @server_cert
    ctx.key = @server_key
    ctx.cert_store = OpenSSL::X509::Store.new.tap { |s| s.add_cert(@ca) }
    ctx.verify_mode = OpenSSL::SSL::VERIFY_PEER | OpenSSL::SSL::VERIFY_FAIL_IF_NO_PEER_CERT
    ssl = OpenSSL::SSL::SSLServer.new(@tcp, ctx)
    loop do
      begin
        conn = ssl.accept
      rescue OpenSSL::SSL::SSLError
        next
      end
      Thread.new(conn) { |c| answer(c) }
    end
  end

  def answer(conn)
    loop do
      request = conn.gets or break
      path = request.split[1]
      while (line = conn.gets) && line != "\r\n"; end
      body = JSON.generate(FACTS.fetch(path, []))
      conn.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n" \
                 "Content-Length: #{body.bytesize}\r\n\r\n#{body}")
    end
  rescue IOError, OpenSSL::SSL::SSLError, Errno::ECONNRESET
    nil
  ensure
    conn.close
  end

  def make_ca
    key = OpenSSL::PKey::RSA.new(2048)
    cert = base_cert('Test CA', key.public_key)
    cert.issuer = cert.subject
    ext = OpenSSL::X509::ExtensionFactory.new(cert, cert)
    cert.add_extension(ext.create_extension('basicConstraints', 'CA:TRUE', true))
    cert.add_extension(ext.create_extension('keyUsage', 'keyCertSign,cRLSign', true))
    cert.sign(key, OpenSSL::Digest.new('SHA256'))
    [key, cert]
  end

  def issue(common_name, san: nil)
    key = OpenSSL::PKey::RSA.new(2048)
    cert = base_cert(common_name, key.public_key)
    cert.issuer = @ca.subject
    ext = OpenSSL::X509::ExtensionFactory.new(cert, @ca)
    cert.add_extension(ext.create_extension('subjectAltName', san)) if san
    cert.sign(@ca_key, OpenSSL::Digest.new('SHA256'))
    [key, cert]
  end

  def base_cert(common_name, public_key)
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = rand(1 << 64)
    cert.subject = OpenSSL::X509::Name.parse("/CN=#{common_name}")
    cert.public_key = public_key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 3600
    cert
  end

  def path(name)
    File.join(@dir, name)
  end

  def write(name, content)
    File.write(path(name), content)
  end
end
