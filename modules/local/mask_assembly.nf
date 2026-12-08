

process MASK_ASSEMBLY {
    label 'process_small'
    tag "${meta.id}"

    input:
    tuple val(meta), path(contigs), path(bam), val(top_hit)

    output:
    tuple val(meta), path("*.masked.fasta"), emit: output_assembly


    script:
    // can get params here...
    def map_possible_values_tmp = params.QCReport.values().collectEntries{
        // This map is temporary and used to match the interface of the functions used in the later report functions.
            qc_opt -> [qc_opt.search, qc_opt]
        }
    // TODO: wrap these up in one function
    def settings = params.mkrust.assembly_masking
    if(top_hit){
        def search_phrases = ReportFunctions.qc_params_species(map_possible_values_tmp)
        def shortest_token_search_params = ReportFunctions.get_shortest_token(search_phrases)
        def selected_species = ReportFunctions.get_species(top_hit, search_phrases, shortest_token_search_params, params)
        if(selected_species.containsKey("assembly_masking")){
            settings = selected_species.assembly_masking
        }
    }

    """
    MKRust mask -f ${contigs} -b ${bam} -w ${settings.forward_depth} -r ${settings.reverse_depth} -p ${settings.pileup_support} -m ${settings.min_depth} > ${meta.id}.log
    """
}
