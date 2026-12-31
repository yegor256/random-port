# frozen_string_literal: true

# SPDX-FileCopyrightText: Copyright (c) 2018-2026 Yegor Bugayenko
# SPDX-License-Identifier: MIT

require 'qbash'
require 'shellwords'
require 'socket'
require 'threads'
require_relative '../lib/random-port/pool'
require_relative 'test__helper'

# Test suite for RandomPort::Pool.
#
# These tests verify that the pool correctly acquires and releases TCP ports,
# handles thread safety, manages port limits, and properly detects busy ports.
# Author:: Yegor Bugayenko (yegor256@gmail.com)
# Copyright:: Copyright (c) 2018-2026 Yegor Bugayenko
# License:: MIT
class RandomPort::TestPool < Minitest::Test
  def test_acquires_and_releases
    pool = RandomPort::Pool.new
    port = pool.acquire
    TCPServer.new('localhost', port).close
    refute_nil(port)
    assert_predicate(port, :positive?)
    pool.release(port)
  end

  def test_release_returns_nil
    pool = RandomPort::Pool.new
    port = pool.acquire
    assert_equal(1, pool.size)
    assert_nil(pool.release(port))
    assert_equal(0, pool.size)
    assert_nil(pool.release(port))
  end

  def test_acquires_and_releases_three_ports
    pool = RandomPort::Pool.new(limit: 3)
    assert_equal(0, pool.size)
    ports = pool.acquire(3, timeout: 16)
    ports.each do |p|
      TCPServer.new('localhost', p).close
    end
    assert_equal(3, pool.size)
    assert_equal(3, ports.count)
    pool.release(ports)
    assert_equal(0, pool.size)
  end

  def test_skips_truly_busy_port
    port = RandomPort::Pool.new.acquire
    server = TCPServer.new('127.0.0.1', port)
    other = RandomPort::Pool.new(start: port).acquire
    server.close
    refute_equal(other, port)
  end

  def test_skips_externally_busy_port
    skip('Not supported on Windows') if Gem.win_platform?
    ['127.0.0.1', 'localhost', '::1', '0.0.0.0'].each do |host|
      Dir.mktmpdir do |home|
        port = RandomPort::Pool.new.acquire
        started = File.join(home, 'started.txt')
        enough = File.join(home, 'enough.txt')
        t =
          Thread.new do
            qbash(
              [
                'ruby', '-e',
                Shellwords.escape(
                  "
                  require 'socket'
                  require 'fileutils'
                  TCPServer.new('#{host}', #{port})
                  FileUtils.touch('#{started}')
                  loop do
                    break if File.exist?('#{enough}')
                  end
                  "
                )
              ]
            )
          end
        loop do
          break if File.exist?(started)
        end
        other = RandomPort::Pool.new(start: port).acquire
        FileUtils.touch(enough)
        t.join
        refute_equal(other, port)
      end
    end
  end

  def test_acquires_and_releases_three_ports_in_block
    pool = RandomPort::Pool.new(limit: 3)
    assert_equal(0, pool.size)
    pool.acquire(3, timeout: 16) do |ports|
      assert_kind_of(Array, ports)
      assert_equal(3, ports.count)
      assert_equal(3, pool.size)
      ports.each do |p|
        TCPServer.new('localhost', p).close
      end
    end
    assert_equal(0, pool.size)
  end

  def test_acquires_and_releases_in_block
    result =
      RandomPort::Pool.new.acquire do |port|
        refute_nil(port)
        assert_predicate(port, :positive?)
        123
      end
    assert_equal(123, result)
  end

  def test_acquires_and_releases_in_threads
    pool = RandomPort::Pool.new
    Threads.new(100).assert do
      pool.acquire(5) do |ports|
        ports.each do |p|
          TCPServer.new('localhost', p).close
        end
      end
    end
  end

  def test_acquires_and_releases_safely
    pool = RandomPort::Pool.new
    assert_raises(StandardError) do
      pool.acquire do
        raise(StandardError, 'Intended')
      end
    end
    assert_predicate(pool.count, :zero?)
  end

  def test_acquires_and_releases_from_singleton
    RandomPort::Pool::SINGLETON.acquire do |port|
      refute_nil(port)
      assert_predicate(port, :positive?)
    end
  end

  def test_acquires_unique_numbers
    total = 25
    nums = (0..(total - 1)).map { RandomPort::Pool::SINGLETON.acquire }
    nums.uniq!
    assert_equal(total, nums.count)
  end

  def test_acquires_unique_numbers_in_block
    total = 25
    numbers =
      (0..(total - 1)).map do
        RandomPort::Pool::SINGLETON.acquire do |port|
          port
        end
      end
    assert_equal(total, numbers.uniq.count)
  end

  def test_rejects_zero_ports
    pool = RandomPort::Pool.new
    error =
      assert_raises(ArgumentError) do
        pool.acquire(0)
      end
    assert_match(/positive integer/, error.message)
  end

  def test_rejects_negative_ports
    pool = RandomPort::Pool.new
    assert_raises(ArgumentError) do
      pool.acquire(-1)
    end
  end

  def test_raises_when_too_many
    pool = RandomPort::Pool.new(limit: 1)
    pool.acquire
    assert_raises(RandomPort::Pool::Timeout) do
      pool.acquire(timeout: 0.1)
    end
  end

  def test_rejects_zero_limit
    error =
      assert_raises(ArgumentError) do
        RandomPort::Pool.new(limit: 0)
      end
    assert_match(/positive integer/, error.message)
  end

  def test_rejects_negative_limit
    error =
      assert_raises(ArgumentError) do
        RandomPort::Pool.new(limit: -1)
      end
    assert_match(/positive integer/, error.message)
  end

  def test_acquires_unique_numbers_in_no_sync_mode
    total = 25
    pool = RandomPort::Pool.new(sync: false)
    nums = (0..(total - 1)).map { pool.acquire }
    nums.uniq!
    assert_equal(total, nums.count)
  end

  def test_skips_addr_not_available_error
    impl = TCPServer.method(:new)
    stub =
      lambda do |host, port|
        raise(Errno::EADDRNOTAVAIL) if %w[127.0.0.1 ::1].include?(host)
        impl.call(host, port)
      end
    TCPServer.stub(:new, stub) do
      pool = RandomPort::Pool.new
      port = pool.acquire
      refute_nil(port)
      assert_predicate(port, :positive?)
      pool.release(port)
    end
  end

  def test_wraps_around_to_start_instead_of_zero
    fake =
      Class.new do
        def close; end
      end
    stub =
      lambda do |_host, _port|
        fake.new
      end
    TCPServer.stub(:new, stub) do
      pool = RandomPort::Pool.new(start: 65_530)
      ports = (0..9).map { pool.acquire { |p| p } }
      assert_equal(10, ports.count)
      ports.each do |p|
        refute_equal(0, p)
        assert_predicate(p, :positive?)
        assert_operator(p, :>=, 65_530)
      end
    end
  end
end
