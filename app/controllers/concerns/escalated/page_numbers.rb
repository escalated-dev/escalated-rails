# frozen_string_literal: true

module Escalated
  # The page a list request asks for, kept to numbers the database can use.
  module PageNumbers
    extend ActiveSupport::Concern

    MAX_PAGE = 1_000_000
    MAX_PER_PAGE = 1_000

    private

    # [page, rows per page]. A page size that is not a positive number gives
    # the default.
    def requested_page(default_per_page)
      per = params[:per_page].to_s.to_i
      per = default_per_page unless per.positive?
      [params[:page].to_s.to_i.clamp(1, MAX_PAGE), [per, MAX_PER_PAGE].min]
    end
  end
end
