module Hadlar
  class TeaseCandidatesTest < TestCase
    NOW = Time.utc(2026, 11, 28, 3, 0, 0)

    def setup
      @followers = ['10', '11']
      @stopped = []
      @subject = subject
    end

    def subject(followed_by: nil)
      return TeaseCandidates.new(
        own_id: '1',
        followed_by: followed_by || ->(id) {@followers.include?(id)},
        stopped: ->(id) {@stopped.include?(id)},
        clock: -> {NOW},
        ignore_tags: ['Default'],
      )
    end

    def status(**overrides)
      account = {'id' => '10', 'acct' => 'alice', 'bot' => false}.merge(overrides.delete(:account) || {})
      return {
        'id' => '100',
        'account' => account,
        'visibility' => 'public',
        'created_at' => (NOW - 60).iso8601,
        'content' => '<p>今日はいい天気だから散歩に行こうと思う</p>',
        'spoiler_text' => '',
        'sensitive' => false,
        'media_attachments' => [],
        'mentions' => [],
        'tags' => [],
        'reblog' => nil,
        'in_reply_to_id' => nil,
        'in_reply_to_account_id' => nil,
        'poll' => nil,
        'card' => nil,
      }.merge(overrides.transform_keys(&:to_s))
    end

    def test_a_plain_public_post_by_a_local_follower_passes
      assert_nil(@subject.reason(status))
      assert_equal(['100'], @subject.select([status, status(id: '101', visibility: 'unlisted')]).map {|s| s['id']})
    end

    # 🔴 **フォロワーだけ・サーバーは問わない**（#25・オーナー 2026-12-21）。
    def test_followers_on_any_server
      assert_equal(:not_follower, @subject.reason(status(account: {'id' => '99'})))
      assert_nil(@subject.reason(status(account: {'acct' => 'bob@example.com'})))
      assert_equal(:not_follower, @subject.reason(status(account: {'id' => '99', 'acct' => 'bob@example.com'})))
      assert_equal(:own, @subject.reason(status(account: {'id' => '1'})))
      assert_equal(:bot, @subject.reason(status(account: {'bot' => true})))
    end

    # 🔴 **一覧が引けなければ落とす**（空の一覧で「絡んでよい」と答えない）。
    def test_unknown_followers_are_dropped
      failing = subject(followed_by: ->(_id) {raise Ginseng::GatewayError, 'followers: not loaded yet'})

      assert_equal(:followers_unknown, failing.reason(status))
    end

    # 🔴 **返事を止めている相手（block・ペナルティ・絡むな）には絡まない。**
    def test_stopped_accounts_are_dropped
      @stopped.push('10')

      assert_equal(:stopped, @subject.reason(status))
    end

    # 🔴 **既定の判定は block・ペナルティ・「絡むな」を見る**（#39）。
    def test_the_default_stop_includes_opt_outs
      repository = ChatRepository.new(empty_db)
      subject = TeaseCandidates.new(own_id: '1', followed_by: ->(_id) {true}, clock: -> {NOW})
      subject.instance_variable_set(:@repository, repository)

      assert_nil(subject.reason(status))
      repository.opt_out('10', 'alice')

      assert_equal(:stopped, subject.reason(status))
    end

    # 🔴 **`public` だけ** — フォロワー限定はホームに来ても、中身を別の集合へ出さない。
    def test_only_public_posts
      ['unlisted', 'private', 'direct'].each do |visibility|
        assert_equal(:not_public, @subject.reason(status(visibility:)))
      end
    end

    # 🔴 **CW・タグ・URL・画像などは 0.2 では絡まない**（オーナー 2026-11-28）。
    def test_posts_with_extras_are_dropped
      {
        reblog: [{reblog: {'id' => '5'}}],
        reply: [{in_reply_to_id: '5'}, {in_reply_to_account_id: '10'}],
        spoiler: [{spoiler_text: 'ネタバレ'}],
        sensitive: [{sensitive: true}],
        media: [{media_attachments: [{'id' => '1'}]}],
        poll: [{poll: {'id' => '1'}}],
        quote: [{quote: {'id' => '1'}}],
        mention: [{mentions: [{'id' => '11'}]}],
        tag: [
          {content: '<p>今日はいい天気だから #散歩 に行こうと思う</p>', tags: [{'name' => '散歩'}]},
          {content: '<p>観てくれよな、始まるぞ</p><p>#default #実況</p>', tags: [{'name' => 'default'}, {'name' => '実況'}]},
          {tags: [{'name' => 'エア番組'}]},
        ],
        url: [
          {card: {'url' => 'https://example.com'}},
          {content: '<p>見てこれ https://example.com/a すごい</p>'},
          {content: '<p>このニュースを見てほしい <a href="https://example.com/news">記事はこちら</a></p>'},
        ],
      }.each do |reason, cases|
        cases.each {|fields| assert_equal(reason, @subject.reason(status(**fields)), fields.inspect)}
      end
    end

    # 🔴 **サーバーが毎回付ける既定のタグは数えない**（オーナー 2026-11-28）。⚠ 数えると公開の投稿がすべて落ちる。
    def test_default_tags_are_ignored
      assert_nil(@subject.reason(status(tags: [{'name' => 'default'}])))
      assert_nil(@subject.reason(status(tags: [{'name' => 'DEFAULT'}])))
      linked = '<p>今日はいい天気だから散歩に行こうと思う<br><a href="https://example.com/tags/default" class="mention hashtag" rel="tag">#<span>default</span></a></p>'

      assert_nil(@subject.reason(status(content: linked, tags: [{'name' => 'default'}])))
    end

    # 🔴 **最後の行にまとまったタグは数えない**（モロヘイヤが辞書から足す・#59）。
    def test_trailing_tags_are_ignored
      content = '<p>今日はいい天気だから散歩に行こうと思う</p><p>#default #作品の名前 #人の名前</p>'
      tags = ['default', '作品の名前', '人の名前'].map {|name| {'name' => name}}

      assert_nil(@subject.reason(status(content:, tags:)))
    end

    # 🔴 **Misskey のタグのリンクには class が無い**（#59）。⚠ ほかのリンクは、これまでどおり落とす。
    def test_misskey_tag_links_are_not_urls
      tag = '<a href="https://example.com/tags/default" rel="nofollow noopener" target="_blank">#default</a>'
      body = '今日はいい天気だから散歩に行こうと思う'
      link = '<a href="https://example.com/news" rel="nofollow noopener" target="_blank">記事はこちら</a>'
      tags = [{'name' => 'default'}]

      assert_nil(@subject.reason(status(content: "<p>#{body}<br><br>#{tag}</p>", tags:)))
      assert_nil(@subject.reason(status(content: "<p>#{body}</p><p>#{tag.sub('#default', '#ＤＥＦＡＵＬＴ')}</p>", tags:)))
      assert_equal(:url, @subject.reason(status(content: "<p>#{body} #{link}<br><br>#{tag}</p>", tags:)))
      # 🔴 タグに見えるだけの、記事へのリンク（Codex）
      news = '<a href="https://example.com/news">#ニュース</a>'

      assert_equal(:url, @subject.reason(status(content: "<p>#{body}</p><p>#{news}</p>", tags:)))
    end

    # ⚠ **足されたタグの字数で、短い投稿が下限を越えない。**
    def test_tags_do_not_count_as_length
      assert_equal(:short, @subject.reason(status(content: '<p>ねむい</p><p>#default #とても長い作品の名前のタグ</p>')))
      assert_equal(:long, @subject.reason(status(content: "<p>今日はいい天気だから散歩に行こう</p><p>#{'#とても長いタグ ' * 80}</p>")))
    end

    def test_length_and_age
      assert_equal(:short, @subject.reason(status(content: '<p>ねむい</p>')))
      assert_equal(:long, @subject.reason(status(content: "<p>#{'あ' * 301}</p>")))
      assert_equal(:stale, @subject.reason(status(created_at: (NOW - (16 * 60)).iso8601)))
      assert_equal(:stale, @subject.reason(status(created_at: 'not a time')))
    end

    # ⚠ **安い判定から先に見る** — 中身で落ちる投稿のために一覧を引かない。
    def test_content_is_checked_before_the_roster
      calls = 0
      counting = subject(followed_by: ->(_id) {(calls += 1) && true})
      counting.reason(status(visibility: 'private'))

      assert_equal(0, calls)
    end
  end
end
