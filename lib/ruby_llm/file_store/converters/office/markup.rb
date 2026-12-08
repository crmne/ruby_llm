# frozen_string_literal: true

module RubyLLM
  class FileStore
    module Converters
      module Office
        # Walks the tags of an Office XML part from left to right, so its
        # time grows with the part's size whatever the part holds: nothing
        # backtracks over unclosed tags. Names lose their prefix, since
        # generators pick their own. Parts are binary Strings.
        class Markup # :nodoc:
          ENTITIES = { 'amp' => '&', 'lt' => '<', 'gt' => '>', 'quot' => '"', 'apos' => "'" }.freeze
          ENTITY = /&(?:#(\d+)|#x(\h+)|(amp|lt|gt|quot|apos));/
          NAME = %r{\A(?:[^\s:/]+:)?([^\s/]+)}
          ATTRIBUTES = Hash.new do |patterns, name|
            patterns[name] = /\s#{Regexp.escape(name)}[ \t\r\n]*=[ \t\r\n]*(?:"([^"]*)"|'([^']*)')/
          end
          PREFIXED = Hash.new do |patterns, name|
            patterns[name] = /\s(?:[\w.-]+:)?#{Regexp.escape(name)}[ \t\r\n]*=[ \t\r\n]*(?:"([^"]*)"|'([^']*)')/
          end
          RELATIONSHIP_ID = /\s[\w.-]+:id[ \t\r\n]*=[ \t\r\n]*(?:"([^"]*)"|'([^']*)')/
          SLASH = 47
          QUESTION = 63
          BANG = 33
          COMMENT = '<!--'
          CDATA = '<![CDATA['
          private_constant :ENTITIES, :ENTITY, :NAME, :ATTRIBUTES, :PREFIXED, :RELATIONSHIP_ID, :SLASH, :QUESTION,
                           :BANG, :COMMENT, :CDATA

          class << self
            # Yields <tt>:open</tt>, <tt>:empty</tt>, or <tt>:close</tt> with
            # each tag's name and its source, and <tt>:text</tt> with nil and
            # the text between tags, leaving out the elements named in +skip+.
            def scan(xml, skip: [], &)
              new(xml.to_s.b, skip, &).run
            end

            # Returns the source of each tag named +name+.
            def tags(xml, name)
              found = []
              scan(xml) { |kind, tag_name, source| found << source if tag_name == name && kind != :close }
              found
            end

            # Returns the value of an attribute in a tag's source, unescaped.
            def attribute(tag, name)
              match = ATTRIBUTES[name].match(tag.to_s)
              unescape(match[1] || match[2]) if match
            end

            # Returns the value of an attribute under any prefix, or none.
            def prefixed(tag, name)
              match = PREFIXED[name].match(tag.to_s)
              unescape(match[1] || match[2]) if match
            end

            # Returns the prefixed +id+ attribute of a tag's source, whatever
            # its prefix, which is how a part refers to a relationship.
            def relationship_id(tag)
              match = RELATIONSHIP_ID.match(tag.to_s)
              unescape(match[1] || match[2]) if match
            end

            # Returns +text+ as UTF-8, with the entities XML defines replaced.
            def unescape(text)
              text = text.to_s.dup.force_encoding(Encoding::UTF_8).scrub
              return text unless text.include?('&')

              text.gsub(ENTITY) do
                named = Regexp.last_match(3)
                next ENTITIES.fetch(named) if named

                character(Regexp.last_match(1)&.to_i || Regexp.last_match(2).to_i(16))
              end
            end

            private

            def character(code)
              [code].pack('U').then { |text| text.valid_encoding? ? text : '' }
            rescue RangeError
              ''
            end
          end

          def initialize(xml, skip, &block)
            @xml = xml
            @skip = skip
            @block = block
            @position = 0
            @skipping = nil
            @depth = 0
          end

          def run
            while (start = @xml.index('<', @position))
              @block.call(:text, nil, @xml.byteslice(@position, start - @position)) if start > @position && !@skipping
              finish = end_of(start)
              break unless finish

              @position = finish + 1
              tag(start, finish)
            end
          end

          private

          def end_of(start)
            case @xml.getbyte(start + 1)
            when QUESTION then ending('?>', start)
            when BANG then declaration_end(start)
            else tag_end(start)
            end
          end

          def declaration_end(start)
            return ending('-->', start + COMMENT.size) if at?(COMMENT, start)

            at?(CDATA, start) ? ending(']]>', start + CDATA.size) : @xml.index('>', start)
          end

          def tag_end(start)
            position = start + 1
            while (position = @xml.index(/['">]/, position))
              delimiter = @xml.byteslice(position, 1)
              return position if delimiter == '>'

              closing = @xml.index(delimiter, position + 1)
              return unless closing

              position = closing + 1
            end
          end

          def ending(delimiter, position)
            found = @xml.index(delimiter, position)
            found + delimiter.size - 1 if found
          end

          def at?(markup, position)
            @xml.byteslice(position, markup.size) == markup
          end

          def tag(start, finish)
            first = @xml.getbyte(start + 1)
            return if first == QUESTION
            return cdata(start, finish) if first == BANG

            if first == SLASH
              closing(name_of(@xml.byteslice(start + 2, finish - start - 2)))
            else
              opening(@xml.byteslice(start + 1, finish - start - 1))
            end
          end

          # Readers unescape the text they are given, and CDATA has no entities.
          def cdata(start, finish)
            return if @skipping || !at?(CDATA, start)

            from = start + CDATA.size
            @block.call(:text, nil, @xml.byteslice(from, finish - from - 2).gsub('&', '&amp;'))
          end

          def opening(source)
            name = name_of(source)
            empty = source.end_with?('/')
            return count(name, empty) if @skipping
            return start_skipping(name) if !empty && @skip.include?(name)

            @block.call(empty ? :empty : :open, name, source)
          end

          def closing(name)
            return @block.call(:close, name, nil) unless @skipping

            @depth -= 1 if name == @skipping
            @skipping = nil if @depth.zero?
          end

          def count(name, empty)
            @depth += 1 if name == @skipping && !empty
          end

          def start_skipping(name)
            @skipping = name
            @depth = 1
          end

          def name_of(source)
            source[NAME, 1].to_s
          end
        end
      end
    end
  end
end
