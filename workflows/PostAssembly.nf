/* A workflow for post assembly workflow steps

2023-07-25: Matthew Wells
*/



// nf-core modules




// Sub workflows for assembly
include { QC_ASSEMBLIES as QC_ASSEMBLY } from '../subworkflows/local/qc_assemblies'
//include { QC_ASSEMBLIES as QC_HYBRID_ASSEMBLY } from '../subworkflows/local/qc_assemblies'
include { DETERMINE_SPECIES } from '../subworkflows/local/determine_species'
include { POLISH_ASSEMBLIES } from '../subworkflows/local/polish_assemblies'
include { HYBRID_ASSEMBLY } from '../subworkflows/local/hybrid_assembly'
include { ANNOTATE_GENOMES } from '../subworkflows/local/annotate_genomes.nf'
include { SUBTYPE_GENOME } from '../subworkflows/local/subtype_genome.nf'
include { SPLIT_METAGENOMIC } from '../subworkflows/local/split_metagenomic.nf'
include { LOCIDEX } from '../subworkflows/local/locidex.nf'

include { MINIMAP2_INDEX } from "../modules/local/minimap2_index.nf"
include { MINIMAP2_MAP } from "../modules/local/minimap2_map.nf"
include { MASK_ASSEMBLY } from "../modules/local/mask_assembly.nf"

/*
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
    RUN MAIN WORKFLOW
~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
*/


process PUBLISH_FINAL_ASSEMBLIES {
    tag "$meta.id"
    label "process_low"
    container "${workflow.containerEngine == 'singularity' || workflow.containerEngine == 'apptainer' ? task.ext.parameters.get('singularity') : task.ext.parameters.get('docker')}"


    input:
    tuple val(meta), path(contigs)

    output:
    tuple val(meta), path("*/*"), emit: final_assembly
    path "versions.yml", emit: versions

    script:
    """
    mkdir ${meta.sample}
    for i in ${contigs.join(" ")}
    do
        mv \$i ${meta.sample}/
    done

    cat <<-END_VERSIONS > versions.yml
    "${task.process}":
        mkdir: \$(echo \$(cat --version 2>&1) | sed 's/^.*coreutils) //; s/ .*\$//')
        mv: \$(echo \$(touch --version 2>&1) | sed 's/^.*coreutils) //; s/ .*\$//')
    END_VERSIONS
    """
}

// TODO add in read binning for metagenomic workflow afterwards


workflow POST_ASSEMBLY {
    take:
        final_assembly // meta, contigs
        ch_cleaned_reads // meta, reads
        ch_versions

    main:

    ch_reports = Channel.empty()
    metagenomic_samples = final_assembly.branch{
        metagenomic: it[0].metagenomic // seperate out metagenomic samples
        isolate: true
    }

    divided_samples = SPLIT_METAGENOMIC(metagenomic_samples.metagenomic)
    // TODO when output is formalized mix this info back in

    // TODO: need to have the assembly being QC'd masked first
    ch_final_assembly = metagenomic_samples.isolate.mix(divided_samples.divided_contigs.map{
        meta, contigs -> tuple(meta, contigs, []) // empty brackets as no reads to add
    })


    QC_ASSEMBLY(ch_final_assembly)
    quast_data = QC_ASSEMBLY.out.quast_data.map{
        meta, report, contigs -> tuple(meta, report)
    }

    ch_versions = ch_versions.mix(QC_ASSEMBLY.out.versions)
    ch_reports = ch_reports.mix(QC_ASSEMBLY.out.reports)



    ch_filtered_contigs = QC_ASSEMBLY.out.contigs_out
    ch_speciation = Channel.empty()
    top_hit = channel.empty()
    if(!params.skip_species_classification){
        // Need to move DETERMINE_SPECIES into the QC Assemblies workflow
        ch_speciation = DETERMINE_SPECIES(ch_filtered_contigs)
        // Have parameters for masking returned from the Determins species workflow
        top_hit = ch_speciation.top_hit
        ch_versions = ch_versions.mix(ch_speciation.versions)
        ch_reports = ch_reports.mix(ch_speciation.reports)

    }else{
        log.info "Skipping running of Kraken2 or mash for speciation"
    }

    // Masking is controlled by a predicate in the config, if it is enabled
    // and speciation is selected then organism specific settings will be used
    // otherwise a global setting can be used. Need to allow for the masking if
    // assembly QC is skipped as well. As we need a same file that is generated,
    // and a mapped file is not passed out of pilon either.
    //
    // While more computationally intesive it is probably better to just map the reads again
    // as mapping is done with the same settings for every assembly.
    // Joined reads
    if(!params.skip_assembly_masking){
        ch_minimap2_idx = MINIMAP2_INDEX(ch_filtered_contigs)
        ch_versions.mix(ch_minimap2_idx.versions)
        ch_reads_idx = ch_cleaned_reads.join(ch_minimap2_idx.index)
        output_paf = Channel.value(false)
        ch_minimap2_mapped = MINIMAP2_MAP(ch_reads_idx.join(ch_filtered_contigs), output_paf)
        ch_mapped_data = ch_minimap2_mapped.mapped_data.map {
            meta, _reads, sam, contigs -> tuple(meta, contigs, sam)
        }
        // May need to add a process to convert sam to sorted bam
        // if species classification skipped can use the default settings for masking
        if(params.skip_species_classification){
           ch_mapped_data = ch_mapped_data.map {
               meta, contigs, sam -> tuple(meta, contigs, sam, []) // default no tophit value
           }
        }else{
            // Need to get specific parameters here
            ch_mapped_data = ch_mapped_data.join(top_hit)
        }
        masked_data = MASK_ASSEMBLY(ch_mapped_data)
        ch_filtered_contigs = masked_data.output_assembly
    }


    //if(!params.skip_subtyping && !params.run_kraken && !params.skip_species_classification){
    if(!params.skip_subtyping && !params.skip_species_classification){
        SUBTYPE_GENOME(ch_filtered_contigs, top_hit)
        ch_reports = ch_reports.mix(SUBTYPE_GENOME.out.reports)
        ch_versions = ch_versions.mix(SUBTYPE_GENOME.out.versions)

    }else if(params.run_kraken && !params.skip_subtyping){
        log.warn "Automatic subtyping of serotypes is not supported with kraken classification."
    }else{
        log.info "No subtyping of assemblies performed"
    }


    if(!params.skip_allele_calling){
        if (!params.skip_species_classification || params.override_allele_scheme){
            LOCIDEX(ch_filtered_contigs, top_hit)
            ch_versions = ch_versions.mix(LOCIDEX.out.versions)
            ch_reports = ch_reports.mix(LOCIDEX.out.reports)
        }else{
            log.info "Skipping locidex since there is no '--override_allele_scheme' set and '--skip_species_classification' is enabled"
        }
    }

    pub_final_assembly = PUBLISH_FINAL_ASSEMBLIES(ch_filtered_contigs)
    ch_versions = ch_versions.mix(pub_final_assembly.versions)

    ANNOTATE_GENOMES(ch_filtered_contigs, top_hit)
    ch_reports = ch_reports.mix(ANNOTATE_GENOMES.out.reports)
    ch_versions = ch_versions.mix(ANNOTATE_GENOMES.out.versions)


    emit:
    quast_table = QC_ASSEMBLY.out.quast_data
    reports = ch_reports
    versions = ch_versions
}
