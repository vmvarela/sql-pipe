WITH catalog AS (
    SELECT id, context_length,
           json_extract(pricing, '$.prompt') AS prompt,
           json_extract(pricing, '$.completion') AS completion,
           coalesce(json_extract(pricing, '$.request'), 0) AS request_fee
    FROM t
    WHERE CAST(context_length AS INTEGER) >= CAST(:context AS INTEGER)
      AND (:providers = '' OR instr(
          ',' || lower(:providers) || ',',
          ',' || lower(substr(id, 1, instr(id, '/') - 1)) || ','
      ) > 0)
      AND (:tools = '0' OR EXISTS (
          SELECT 1 FROM json_each(supported_parameters) WHERE value = 'tools'
      ))
      AND (:vision = '0' OR EXISTS (
          SELECT 1 FROM json_each(architecture, '$.input_modalities') WHERE value = 'image'
      ))
), costs AS (
    SELECT id, CAST(context_length AS INTEGER) AS context_length,
           CAST(prompt AS REAL) AS input_rate,
           CAST(completion AS REAL) AS output_rate,
           round(prompt * CAST(:input AS INTEGER)
               + completion * CAST(:output AS INTEGER), 12) AS cost
    FROM catalog
    -- OpenRouter quotes prices as strings. A plain CAST would price "N/A" at zero.
    WHERE CASE WHEN json_valid(prompt) THEN json_type(prompt) IN ('integer', 'real') END
      AND CASE WHEN json_valid(completion) THEN json_type(completion) IN ('integer', 'real') END
      AND CASE WHEN json_valid(request_fee) THEN json_type(request_fee) IN ('integer', 'real') END
      AND CAST(request_fee AS REAL) = 0
      AND CAST(prompt AS REAL) >= 0 AND CAST(completion AS REAL) >= 0
)
SELECT id AS model, context_length,
       round(input_rate * 1000000, 6) AS input_usd_per_m,
       round(output_rate * 1000000, 6) AS output_usd_per_m,
       round(cost, 6) AS monthly_usd
FROM costs
WHERE :budget = '' OR cost <= CAST(:budget AS REAL)
ORDER BY cost, id
LIMIT CAST(:limit AS INTEGER)
