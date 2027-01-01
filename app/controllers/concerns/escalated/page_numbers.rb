# frozen_string_literal: true

module Escalated
  # The page a list request asks for, kept to numbers the database can use.
  module PageNumbers
    extend ActiveSupport::Concern

    # Databases keep the offset in 64 bits; no list is this long.
    MAX_OFFSET = 2**62
    MAX_PER_PAGE = 1_000

    private

    # [page, rows per page]. A page size that is not a positive number gives
    # the default.
    def requested_page(default_per_page)
      per = params[:per_page].to_s.to_i
      per = default_per_page unless per.positive?
      per = [per, MAX_PER_PAGE].min
      [params[:page].to_s.to_i.clamp(1, MAX_OFFSET / per), per]
    end
  end
end
